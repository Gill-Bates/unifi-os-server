#!/usr/bin/env python3
#
# docker/uos_diagnostics/detect.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Environment layer: PostgreSQL instance, MongoDB unit/port/data path. No rendering."""

import re
import shlex
from dataclasses import dataclass
from typing import Callable, Optional

from .rootfs import RootFS
from .running import find_mongod, opt, parse_mongo_conf
from .systemd import Systemd
from .textutil import is_abs_path

PG_ROOT = "/var/lib/postgresql"
_VERSION_DIR = re.compile(r"\A[0-9]+(\.[0-9]+)?\Z")
_CLUSTER = re.compile(r"\A[A-Za-z0-9_.-]+\Z")
MONGO_UNITS = ("unifi-mongodb",)
MONGO_CONFIGS = ("/etc/mongod.conf", "/etc/mongodb.conf")
MONGO_DATA_CANDIDATES = ("/data/unifi/data/db", "/var/lib/mongodb")


@dataclass
class PgConnection:
    port: Optional[int]
    socket_dir: Optional[str]
    source: str

    def psql_args(self) -> list[str]:
        args: list[str] = []
        if self.socket_dir:
            args += ["-h", self.socket_dir]
        if self.port:
            args += ["-p", str(self.port)]
        return args

    def describe(self) -> str:
        return "port {}, socket {} ({})".format(self.port or "default", self.socket_dir or "default", self.source)


@dataclass
class PgSelection:
    major: str
    cluster: str
    source: str

    @property
    def unit(self) -> str:
        return f"postgresql@{self.major}-{self.cluster}"

    @property
    def data_dir(self) -> str:
        return f"{PG_ROOT}/{self.major}/{self.cluster}"

    @property
    def bin_dir(self) -> str:
        return f"/usr/lib/postgresql/{self.major}/bin"


def _vkey(major: str) -> tuple[int, ...]:
    return tuple(int(part) for part in major.split("."))


def _start_conf_auto(rootfs: RootFS, major: str, cluster: str) -> bool:
    text = rootfs.read_text(f"/etc/postgresql/{major}/{cluster}/start.conf", 4096)
    if text is None:
        return True
    for raw in text.splitlines():
        line = raw.strip()
        if line and not line.startswith("#"):
            match = re.match(r"[a-z]*", line)
            return (match.group(0) if match else "") == "auto"
    return False


NO_CLUSTER = "no initialized PostgreSQL cluster"
NO_SERVER = "PostgreSQL server binaries missing for existing cluster"
SERVER_HINT = "Upgrade manually (pg_upgrade or dump/restore) or use an image that ships the matching PostgreSQL server."
POSTMASTER_PID_LINES = 5  # pid, data dir, start time, port, socket dir


Pair = tuple[str, str]


def _installed_majors(rootfs: RootFS) -> list[str]:
    return sorted(
        {
            p.split("/")[4]
            for p in rootfs.glob("/usr/lib/postgresql/*/bin/postgres")
            if rootfs.is_executable(p) and _VERSION_DIR.match(p.split("/")[4])
        },
        key=_vkey,
    )


def _existing_clusters(rootfs: RootFS) -> tuple[list[Pair], str]:
    """Initialized (major, cluster) pairs, or an error text when a PG_VERSION contradicts its directory."""
    existing: list[Pair] = []
    for path in rootfs.glob(PG_ROOT + "/*/*/PG_VERSION"):
        parts = path.split("/")
        major, cluster = parts[4], parts[5]
        if not (_VERSION_DIR.match(major) and _CLUSTER.match(cluster)):
            continue
        content = "".join((rootfs.read_text(path, 64) or "").split())
        if content != major:
            return [], "PG_VERSION in {} does not match its directory major {}".format(path.rsplit("/", 1)[0], major)
        existing.append((major, cluster))
    return existing, ""


def _select_existing(
    existing: list[Pair], installed: list[str], unit_active: Callable[[str], Optional[bool]]
) -> tuple[Optional[PgSelection], str]:
    names = ["{}/{}".format(*pair) for pair in existing]
    usable = [pair for pair in existing if pair[0] in installed]
    if len(usable) == 1:
        return PgSelection(usable[0][0], usable[0][1], "existing cluster"), ""
    if not usable:
        return None, (
            "{}: {}; installed binaries are {}".format(NO_SERVER, " ".join(names), " ".join(installed) or "none")
        )
    active = [pair for pair in usable if unit_active("postgresql@{}-{}".format(*pair)) is True]
    if len(active) == 1:
        return PgSelection(active[0][0], active[0][1], "existing cluster with the active unit"), ""
    return None, (
        "Several PostgreSQL clusters with installed binaries ({}); remove the unused one".format(
            " ".join("{}/{}".format(*pair) for pair in usable)
        )
    )


def _configured_clusters(rootfs: RootFS, installed: list[str]) -> tuple[list[Pair], list[Pair]]:
    """Auto-start clusters of /etc/postgresql and the UniFi cluster defaults of /etc/default/postgresql."""
    configured: list[Pair] = []
    for major in installed:
        for conf in rootfs.glob(f"/etc/postgresql/{major}/*/postgresql.conf"):
            cluster = conf.split("/")[4]
            if _CLUSTER.match(cluster) and _start_conf_auto(rootfs, major, cluster):
                configured.append((major, cluster))
    unifi: list[Pair] = []
    for path in rootfs.glob("/etc/default/postgresql/*"):
        match = re.match(r"\A([0-9]+(?:\.[0-9]+)?)-([A-Za-z0-9_.-]+)\Z", path.rsplit("/", 1)[1])
        if match and match.group(1) in installed:
            unifi.append((match.group(1), match.group(2)))
    return configured, unifi


def _select_single_major(
    rootfs: RootFS, major: str, configured: list[Pair], unifi: list[Pair]
) -> tuple[Optional[PgSelection], str]:
    own = sorted({pair for pair in configured + unifi if pair[0] == major})
    dirs = [p.split("/")[5] for p in rootfs.glob(f"{PG_ROOT}/{major}/*") if rootfs.is_dir(p)]
    if len(own) == 1:
        return PgSelection(major, own[0][1], "configured cluster"), ""
    if len(dirs) == 1:
        return PgSelection(major, dirs[0], "cluster directory"), ""
    if not dirs and not own:
        return None, f"{NO_CLUSTER} under {PG_ROOT}/{major}"
    return None, (
        "Cannot choose a PostgreSQL cluster for major {}: directories {}, configured {}".format(
            major, " ".join(sorted(dirs)) or "none", " ".join(c for _, c in own) or "none"
        )
    )


def select_pg(rootfs: RootFS, unit_active: Callable[[str], Optional[bool]]) -> tuple[Optional[PgSelection], str]:
    """Generalises select_pg_major of the entrypoint from <major>/main to <major>/<cluster>."""
    installed = _installed_majors(rootfs)
    existing, error = _existing_clusters(rootfs)
    if error:
        return None, error
    if existing:
        return _select_existing(existing, installed, unit_active)
    configured, unifi = _configured_clusters(rootfs, installed)
    if len(installed) == 1:
        return _select_single_major(rootfs, installed[0], configured, unifi)
    if len(configured) == 1:
        return PgSelection(configured[0][0], configured[0][1], "auto-start cluster in /etc/postgresql"), ""
    if len(unifi) == 1:
        return PgSelection(unifi[0][0], unifi[0][1], "UniFi cluster default in /etc/default/postgresql"), ""
    return None, (
        "Cannot choose a PostgreSQL major: installed {}, auto-start clusters in /etc/postgresql {}, "
        "UniFi cluster defaults in /etc/default/postgresql {}".format(
            " ".join(installed) or "none",
            " ".join("{}/{}".format(*p) for p in configured) or "none",
            " ".join("{}/{}".format(*p) for p in unifi) or "none",
        )
    )


def pg_connection(rootfs: RootFS, sel: PgSelection) -> Optional[PgConnection]:
    """Port and socket directory of the selected instance; None when nothing is recorded."""
    pid = rootfs.read_text(sel.data_dir + "/postmaster.pid", 4096)
    if pid:
        lines = pid.splitlines()
        if len(lines) >= POSTMASTER_PID_LINES and lines[3].strip().isdigit() and is_abs_path(lines[4].strip()):
            return PgConnection(int(lines[3].strip()), lines[4].strip(), "postmaster.pid")
    conf = rootfs.read_text(f"/etc/postgresql/{sel.major}/{sel.cluster}/postgresql.conf", 65536)
    if conf:
        port = re.search(r"^\s*port\s*=\s*([0-9]+)", conf, re.MULTILINE)
        sock = re.search(r"^\s*unix_socket_directories\s*=\s*'([^',]+)", conf, re.MULTILINE)
        if port or sock:
            directory = sock.group(1) if sock and is_abs_path(sock.group(1)) else None
            return PgConnection(int(port.group(1)) if port else None, directory, "postgresql.conf")
    return None


@dataclass
class MongoInfo:
    unit: str
    unit_found: bool
    port: Optional[int] = None
    port_source: str = ""
    data_dir: Optional[str] = None
    data_source: str = ""
    pid: Optional[int] = None
    scan_complete: bool = True


def _exec_args(unit_text: str) -> list[str]:
    value = ""  # systemd semantics: an empty ExecStart= resets, the last assignment wins
    for raw in unit_text.splitlines():
        line = raw.strip()
        if line.startswith("ExecStart="):
            value = line[len("ExecStart=") :].strip().lstrip("@-+!:")
    try:
        return shlex.split(value)
    except ValueError:
        return value.split()


def _fill_from_unit(info: MongoInfo, args: list[str]) -> None:
    port_arg = opt(args, ("--port",))
    if info.port is None and port_arg and port_arg.isdigit():
        info.port, info.port_source = int(port_arg), "unit ExecStart"
    dbpath = opt(args, ("--dbpath",))
    if info.data_dir is None and dbpath and is_abs_path(dbpath):
        info.data_dir, info.data_source = dbpath, "unit ExecStart"


def detect_mongo(rootfs: RootFS, systemd: Systemd) -> MongoInfo:
    unit, found, text = MONGO_UNITS[0], False, ""
    for candidate in MONGO_UNITS:
        probe = systemd.unit(candidate)
        if probe.status == "found":
            unit, found, text = candidate, True, probe.text
            break
    info = MongoInfo(unit, found)
    running = find_mongod(rootfs)
    if running:
        info.pid = running.pid
        info.port, info.port_source = running.port, running.port_source
        info.data_dir, info.data_source = running.data_dir, running.data_source
        info.scan_complete = running.scan_complete
    args = _exec_args(text)
    _fill_from_unit(info, args)
    conf_paths = [p for p in (opt(args, ("--config", "-f")),) if p and is_abs_path(p)]
    for conf_path in conf_paths + list(MONGO_CONFIGS):
        if info.port is not None and info.data_dir is not None:
            break
        conf = rootfs.read_text(conf_path, 65536)
        if conf is None:
            continue
        port, path = parse_mongo_conf(conf)
        if info.port is None and port is not None:
            info.port, info.port_source = port, conf_path
        if info.data_dir is None and path and is_abs_path(path):
            info.data_dir, info.data_source = path, conf_path
    if info.data_dir is None:
        for candidate in MONGO_DATA_CANDIDATES:
            if rootfs.glob(candidate + "/WiredTiger*") or rootfs.is_file(candidate + "/mongod.lock"):
                info.data_dir, info.data_source = candidate, "directory content"
                break
    return info
