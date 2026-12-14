#!/usr/bin/env python3
#
# docker/uos_diagnostics/checks/volumes.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Volume paths, whether each is a mount point (type and persistence are not proven), and the detected data dirs."""

import os
import re
from pathlib import Path
from typing import Optional

from ..context import VOLUMES, Context
from ..model import SPEC_DISK_MB, CheckResult, Section, Status, fail, na, ok, unknown, warn
from .services import NETWORK_11_MAJOR, unifi_network_version

_DIGITS = re.compile(r"\A[0-9]+\Z")
_REQUIRED_VOLUMES = {"/persistent", "/var/log", "/data", "/var/lib/postgresql", "/var/lib/mongodb"}
_DB_PATHS = {"/var/lib/mongodb": "MongoDB", "/var/lib/postgresql": "PostgreSQL"}


def _volume_of(data_dir: str) -> Optional[str]:
    best = None
    for path, _ in VOLUMES:
        if (data_dir == path or data_dir.startswith(path + "/")) and (best is None or len(path) > len(best)):
            best = path
    return best


def _absent_row(ctx: Context, path: str, label: str) -> CheckResult:
    mnt = ctx.rootfs.path(path)
    ctx.volume_state[path] = "absent"
    if path == "/var/lib/unifi":
        return warn(label, f"directory absent: {mnt}; created when UOS_SYSTEM_IP is set").hint(
            f"Add a volume mount for '{mnt}' in docker-compose.yaml."
        )
    if path not in _REQUIRED_VOLUMES:
        return warn(label, f"directory absent: {mnt}; no active component was found using it").hint(
            f"Add a volume mount for '{mnt}' in docker-compose.yaml if an installed component stores data there."
        )
    return fail(label, f"path does not exist: {mnt}").hint(
        "Create the directory and add a bind-mount in docker-compose.yaml."
    )


def _mounted_row(ctx: Context, label: str, mnt: str) -> CheckResult:
    df = ctx.runner.run(["df", "-k", "--output=avail", mnt])
    avail = df.stdout.splitlines()[-1].replace(" ", "") if df.ran and df.stdout else ""
    if not _DIGITS.match(avail):
        return unknown(label, "free space not determinable ({}: {})".format(df.reason or "df returned no number", mnt))
    free_mb = int(avail) // 1024
    if free_mb < ctx.config.crit_disk_mb:
        return fail(label, f"CRITICAL: {free_mb} MB free ({mnt})").hint(
            "Disk critically low — services may crash or corrupt data."
        )
    if free_mb < SPEC_DISK_MB:
        return ok(label, f"{free_mb} MB free ({mnt}; spec recommends >= {SPEC_DISK_MB} MB)")
    return ok(label, f"{free_mb} MB free ({mnt})")


def _active_db_dirs(ctx: Context, path: str) -> list[str]:
    env = ctx.environment()
    if path == "/var/lib/mongodb":
        return [env.mongo.data_dir] if env.mongo.data_dir else []
    return [inst.data_dir for inst in env.pg_running]


def _unused_db(ctx: Context, path: str) -> Optional[CheckResult]:
    """Row for a database compose target when the detected servers provably keep their data elsewhere."""
    active = _active_db_dirs(ctx, path)
    if not active:
        return None
    for directory in active:
        real = _real_path(ctx, directory)
        if real is not None and _volume_of(real) == path:
            return None
    name = _DB_PATHS[path]
    label = f"Unused {name} path"
    shown = ", ".join(active)
    mnt = ctx.rootfs.path(path)
    ctx.volume_state[path] = "unused"
    if ctx.rootfs.is_dir(path):
        mount = ctx.runner.run(["mountpoint", "-q", mnt])
        if not mount.ran:
            return unknown(label, f"mount state unknown ({mount.reason}: {mnt})")
    try:
        has_files = ctx.rootfs.is_dir(path) and any(Path(mnt).iterdir())
    except OSError:
        return unknown(label, f"not readable: {mnt}")
    if not has_files:
        return na(label, f"{path} is not used by the running servers (data in {shown})")
    return (
        warn(label, f"data present in {path}, not in use ({name} runs from {shown})")
        .hint(f"Seen: files in a path no running {name} server uses.")
        .hint("Next: keep it; check what it holds, then decide whether to archive it yourself.")
    )


def _mounted_parent(ctx: Context, path: str) -> Optional[str]:
    """Nearest ancestor of path (never '/') that is itself a mountpoint, so a volume above it persists the data."""
    parent = path.rsplit("/", 1)[0]
    while parent:
        if ctx.runner.run(["mountpoint", "-q", ctx.rootfs.path(parent)]).ok:
            return parent
        parent = parent.rsplit("/", 1)[0]
    return None


def _volume_row(ctx: Context, path: str, label: str) -> CheckResult:
    mnt = ctx.rootfs.path(path)
    unused = _unused_db(ctx, path) if path in _DB_PATHS else None
    if unused is not None:
        return unused
    if not ctx.rootfs.is_dir(path):
        return _absent_row(ctx, path, label)
    mount = ctx.runner.run(["mountpoint", "-q", mnt])
    if not mount.ran:
        ctx.volume_state[path] = "unknown"
        return unknown(label, f"mount state unknown ({mount.reason}: {mnt})")
    if mount.ok or _mounted_parent(ctx, path):
        ctx.volume_state[path] = "mounted"
        return _mounted_row(ctx, label, mnt)
    ctx.volume_state[path] = "not-mounted"
    return warn(label, "not bind-mounted — data lost when container is recreated").hint(
        f"Add a volume mount for '{mnt}' in docker-compose.yaml."
    )


def build(ctx: Context) -> Section:
    major, reason = unifi_network_version(ctx)
    rows = []
    for path, label in VOLUMES:
        if path == "/var/lib/mongodb" and major is None:
            ctx.volume_state[path] = "unknown"
            rows.append(
                unknown(label, f"UniFi Network version unknown ({reason}) — MongoDB volume requirement not checked")
            )
        elif path == "/var/lib/mongodb" and major >= NETWORK_11_MAJOR:
            continue
        else:
            rows.append(_volume_row(ctx, path, label))
    rows.extend(_persistence(ctx))
    return Section("Bind-Mounts & Volume Paths", rows)


def _real_path(ctx: Context, directory: str) -> Optional[str]:
    """Container path of directory with symlinks resolved; None when it escapes the root."""
    root = os.path.realpath(ctx.rootfs.prefix or "/").rstrip("/")
    real = os.path.realpath(ctx.rootfs.path(directory))
    if real == root or (not root and real == "/"):
        return "/"
    if real.startswith(root + "/"):
        return real[len(root) :]
    return None


def _persistence(ctx: Context) -> list:
    env = ctx.environment()
    targets = []
    major, reason = unifi_network_version(ctx)
    rows = []
    if env.mongo.pid and not env.mongo.data_dir and not env.mongo.scan_complete:
        rows.append(unknown("MongoDB data dir", "data path not found; the mongod.lock search hit its scan limit"))
    if env.mongo.data_dir and major is None:
        rows.append(
            unknown("MongoDB data dir", f"UniFi Network version unknown ({reason}) — MongoDB persistence not checked")
        )
    elif env.mongo.data_dir and major < NETWORK_11_MAJOR:
        targets.append(("MongoDB data dir", env.mongo.data_dir))
    if env.pg_running:
        targets.extend((f"PostgreSQL data dir ({inst.name})", inst.data_dir) for inst in env.pg_running)
    elif env.pg:
        targets.append(("PostgreSQL data dir", env.pg.data_dir))
    for label, directory in targets:
        real = _real_path(ctx, directory)
        if real is None:
            rows.append(warn(label, f"{directory} resolves outside the container root"))
            continue
        shown = directory if real == directory else f"{directory} (resolves to {real})"
        volume = _volume_of(real)
        state = ctx.volume_state.get(volume, "") if volume else ""
        if volume and state == "mounted":
            row = _mounted_row(ctx, label, ctx.rootfs.path(real))
            if row.status is not Status.UNKNOWN:
                row.note = f"{shown} on volume {volume}; {row.note}"
            rows.append(row)
        elif volume and state == "not-mounted":
            continue  # the volume row above already warned once for this missing mount
        elif volume and state == "unknown":
            rows.append(unknown(label, f"persistence of {shown} unknown (mount state of {volume} not checkable)"))
        else:
            rows.append(
                warn(label, f"{shown} is not on a bind-mounted volume — data lost when container is recreated").hint(
                    f"Mount a volume that contains '{directory}'."
                )
            )
    return rows
