#!/usr/bin/env python3
#
# docker/uos_diagnostics/checks/ownership.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Numeric owner of the active PostgreSQL and MongoDB data directories and log files. Read-only."""

import re
from dataclasses import dataclass
from typing import Optional

from ..context import Context
from ..detect import MONGO_CONFIGS, _exec_args, _start_conf_auto
from ..model import CheckResult, Fact, Section, fail, ok, unknown, warn
from ..rootfs import RootFS
from ..running import opt, parse_mongo_logpath
from ..textutil import is_abs_path
from .services import NETWORK_11_MAJOR, unifi_network_version

TITLE = "File Ownership"
PG_USER = "postgres"
PG_LOG_DIR = "/var/log/postgresql"
MAX_LISTED = 5
ID_FIELDS = 3  # name, password, id
_LAYOUT = re.compile(r"/([0-9]+(?:\.[0-9]+)?)/([A-Za-z0-9_.-]+)(?:/data)?/?\Z")
_DATA_DIRECTORY = re.compile(r"^\s*data_directory\s*=\s*'([^']+)'", re.MULTILINE)
_PROC_UID = re.compile(r"^Uid:\s+([0-9]+)\s+([0-9]+)", re.MULTILINE)
_UNIT_USER = re.compile(r"^User=(\S+)", re.MULTILINE)
Owner = tuple[int, int]


@dataclass
class Ids:
    users: dict[int, str]
    names: dict[str, int]
    groups: dict[int, str]


@dataclass
class Expect:
    uid: Optional[int]
    name: str
    source: str
    orphans_break: bool = False  # an owner without a passwd entry already stops the service


@dataclass
class PgDir:
    name: str
    data_dir: str
    active: bool


def load_ids(rootfs: RootFS) -> Optional[Ids]:
    """The passwd and group tables of the (simulated) root; None when passwd is unreadable."""
    passwd = rootfs.read_text("/etc/passwd")
    if passwd is None:
        return None
    ids = Ids({}, {}, {})
    for line in passwd.splitlines():
        parts = line.split(":")
        if len(parts) >= ID_FIELDS and parts[2].isdigit() and parts[0]:
            ids.users.setdefault(int(parts[2]), parts[0])
            ids.names.setdefault(parts[0], int(parts[2]))
    for line in (rootfs.read_text("/etc/group") or "").splitlines():
        parts = line.split(":")
        if len(parts) >= ID_FIELDS and parts[2].isdigit() and parts[0]:
            ids.groups.setdefault(int(parts[2]), parts[0])
    return ids


def _verdict(ids: Ids, owner: Owner, expect: Expect) -> tuple[str, str]:
    """('ok'|'broken'|'unknown', why) for the uid of one path."""
    uid = owner[0]
    if expect.uid is not None and uid == expect.uid:
        return "ok", ""
    if uid not in ids.users and expect.orphans_break:
        return "broken", f"uid {uid} does not resolve to a user"
    if expect.uid is None:
        return "unknown", "expected service user not determinable"
    name = ids.users.get(uid)
    shown = f"uid {uid} ({name})" if name else f"uid {uid}, which does not resolve"
    return "broken", f"{shown} differs from {expect.name or 'the service user'} (uid {expect.uid})"


def _hints(row: CheckResult, path: str, owner: Owner, expect: Expect) -> CheckResult:
    target = f"{expect.name} (uid {expect.uid})" if expect.uid is not None else "the service user"
    row.hint(f"Seen: {path} has the numeric owner {owner[0]}:{owner[1]}; expected {target}.")
    row.hint("Possible cause: data or logs carried over from an install where the service user had another uid.")
    row.hint(
        "Next: compare with 'stat', 'id <service user>' and 'getent passwd <uid>', then correct the owner "
        "of the affected paths only. Do not run a blanket chown."
    )
    return row


def _row(ctx: Context, ids: Ids, label: str, paths: list[str], expect: Expect) -> Optional[CheckResult]:
    found = [(path, ctx.rootfs.owner(path)) for path in paths]
    found = [(path, owner) for path, owner in found if owner is not None]
    if not found:
        return None
    first_unknown: Optional[tuple[str, Owner, str]] = None
    for path, owner in found:
        verdict, why = _verdict(ids, owner, expect)
        if verdict == "broken":
            note = f"{path} is owned by {owner[0]}:{owner[1]} — {why}"
            return _hints(fail(label, note), path, owner, expect)
        if verdict == "unknown" and first_unknown is None:
            first_unknown = (path, owner, why)
    if first_unknown:
        path, owner, why = first_unknown
        return _hints(unknown(label, f"{path} is owned by {owner[0]}:{owner[1]}; {why}"), path, owner, expect)
    for path, (uid, gid) in found:
        if gid not in ids.groups:
            row = warn(label, f"{path} has gid {gid}, which does not resolve to a group (owner {uid}:{gid})")
            return row.hint(
                f"Seen: gid {gid} of {path} is not in the group file. Next: compare with 'getent group {gid}'."
            )
    path, (uid, gid) = found[0]
    return ok(label, f"{uid}:{gid} {ids.users.get(uid, '?')} ({path})")


def _stale(ids: Ids, path: str, owner: Owner, expect: Expect) -> str:
    """Description of an unused path whose owner would break an active one; root-owned files do not count."""
    verdict, _ = _verdict(ids, owner, expect)
    if verdict == "ok" or (verdict == "unknown" and owner[0] in ids.users):
        return ""
    if owner[0] == 0:
        return ""
    return f"{path} {owner[0]}:{owner[1]}"


def _pg_expect(ids: Ids) -> Expect:
    uid = ids.names.get(PG_USER)
    return Expect(uid, PG_USER, "pg_ctlcluster", True)


def _pg_dirs(ctx: Context) -> list[PgDir]:
    rootfs = ctx.rootfs
    dirs: dict[str, PgDir] = {}

    def add(name: str, data_dir: str, active: bool) -> None:
        known = dirs.setdefault(data_dir.rstrip("/"), PgDir(name, data_dir.rstrip("/"), False))
        known.active = known.active or active

    for inst in ctx.environment().pg_running:
        add(inst.name, inst.data_dir, True)
    for conf in rootfs.glob("/etc/postgresql/*/*/postgresql.conf"):
        major, cluster = conf.split("/")[3], conf.split("/")[4]
        declared = _DATA_DIRECTORY.search(rootfs.read_text(conf, 65536) or "")
        if declared and rootfs.is_dir(declared.group(1)) and _start_conf_auto(rootfs, major, cluster):
            add(f"{major}-{cluster}", declared.group(1), True)
    defaults = {path.rsplit("/", 1)[1] for path in rootfs.glob("/etc/default/postgresql/*")}
    for marker in rootfs.glob("/data/postgresql/*/*/data/PG_VERSION") + rootfs.glob(
        "/var/lib/postgresql/*/*/PG_VERSION"
    ):
        data_dir = marker.rsplit("/", 1)[0]
        layout = _LAYOUT.search(data_dir)
        if layout:
            name = f"{layout.group(1)}-{layout.group(2)}"
            add(name, data_dir, name in defaults)
    return sorted(dirs.values(), key=lambda item: item.data_dir)


def _postgres_rows(ctx: Context, ids: Ids) -> list[CheckResult]:
    expect = _pg_expect(ids)
    rows: list[CheckResult] = []
    stale: list[str] = []
    active_logs: set[str] = set()
    for item in _pg_dirs(ctx):
        paths = [item.data_dir, item.data_dir + "/PG_VERSION"]
        if item.active:
            log = f"{PG_LOG_DIR}/postgresql-{item.name}.log"
            active_logs.add(log)
            if expect.uid is None:
                note = f"expected user '{PG_USER}' is not in {ctx.rootfs.path('/etc/passwd')}"
                rows.append(unknown(f"PostgreSQL {item.name} data", note))
                continue
            for label, targets in ((f"PostgreSQL {item.name} data", paths), (f"PostgreSQL {item.name} log", [log])):
                row = _row(ctx, ids, label, targets, expect)
                if row is not None:
                    rows.append(row)
        else:
            stale += [_stale(ids, p, o, expect) for p in paths for o in [ctx.rootfs.owner(p)] if o is not None]
    for path in ctx.rootfs.glob(f"{PG_LOG_DIR}/*"):
        owner = ctx.rootfs.owner(path)
        if owner is not None and path not in active_logs and ctx.rootfs.is_file(path):
            stale.append(_stale(ids, path, owner, expect))
    stale = [text for text in stale if text]
    if stale:
        rows.append(_stale_row(stale))
    return rows


def _stale_row(stale: list[str]) -> CheckResult:
    shown = "; ".join(stale[:MAX_LISTED]) + (f"; … {len(stale) - MAX_LISTED} more" if len(stale) > MAX_LISTED else "")
    row = warn("Unused files", f"{len(stale)} old or unused path(s) with an owner that does not match: {shown}")
    row.hint("Seen: rotated logs or unused data with a numeric owner that does not resolve or is not the service user.")
    row.hint("Possible cause: data or logs carried over from an install where the service user had another uid.")
    return row.hint("Next: they do not stop a service.")


def _mongo_expect(ctx: Context, ids: Ids) -> Expect:
    mongo = ctx.environment().mongo
    if mongo.pid:
        text = ctx.rootfs.read_text(f"/proc/{mongo.pid}/status", 8192) or ""
        match = _PROC_UID.search(text)
        if match:
            uid = int(match.group(2))
            return Expect(uid, ids.users.get(uid, ""), f"mongod[{mongo.pid}] process uid")
    probe = ctx.systemd.unit(mongo.unit)
    users = _UNIT_USER.findall(probe.text) if probe.status == "found" else []
    if users:
        user = users[-1]
        uid = int(user) if user.isdigit() else ids.names.get(user)
        return Expect(uid, user, "unit User=")
    return Expect(None, "", "")


def _mongo_logpath(ctx: Context) -> Optional[str]:
    mongo = ctx.environment().mongo
    args: list[str] = []
    if mongo.pid:
        raw = ctx.rootfs.read_text(f"/proc/{mongo.pid}/cmdline", 65536) or ""
        args = [arg for arg in raw.split("\0") if arg][1:]
    probe = ctx.systemd.unit(mongo.unit)
    if probe.status == "found":
        args = args or _exec_args(probe.text)[1:]
    path = opt(args, ("--logpath",))
    if path:
        return path if is_abs_path(path) else None
    configs = [value for value in (opt(args, ("--config", "-f")),) if value and is_abs_path(value)]
    for conf in configs + list(MONGO_CONFIGS):
        found = parse_mongo_logpath(ctx.rootfs.read_text(conf, 65536) or "")
        if found:
            return found if is_abs_path(found) else None
    return None


def _mongo_rows(ctx: Context, ids: Ids) -> list[CheckResult]:
    mongo = ctx.environment().mongo
    if not mongo.data_dir or not (mongo.pid or mongo.unit_found):
        return []
    expect = _mongo_expect(ctx, ids)
    rows: list[CheckResult] = []
    if expect.uid is None:
        reason = "expected service user not determinable (mongod not running, unit has no usable User=)"
        return [unknown("MongoDB data", reason)]
    data = _row(ctx, ids, "MongoDB data", [mongo.data_dir, mongo.data_dir + "/WiredTiger"], expect)
    log_path = _mongo_logpath(ctx)
    log = _row(ctx, ids, "MongoDB log", [log_path], expect) if log_path else None
    rows += [row for row in (data, log) if row is not None]
    return rows


def build(ctx: Context) -> Section:
    ids = load_ids(ctx.rootfs)
    if ids is None:
        return Section(
            TITLE, [unknown("Owners", f"{ctx.rootfs.path('/etc/passwd')} not readable — owners not resolved")]
        )
    rows: list = _postgres_rows(ctx, ids)
    major, reason = unifi_network_version(ctx)
    if major is None:
        rows.append(
            unknown("MongoDB data", f"UniFi Network version unknown ({reason}) — MongoDB ownership not checked")
        )
    elif major < NETWORK_11_MAJOR:
        rows += _mongo_rows(ctx, ids)
    if not rows:
        rows.append(Fact("Owners", "no PostgreSQL or MongoDB data directory detected"))
    return Section(TITLE, rows)
