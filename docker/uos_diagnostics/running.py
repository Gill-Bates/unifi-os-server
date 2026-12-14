#!/usr/bin/env python3
#
# docker/uos_diagnostics/running.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Running database servers, read from /proc and the PostgreSQL socket locks. No config file outranks them."""

import re
import time
from dataclasses import dataclass
from typing import Optional

from .rootfs import RootFS, ScanLimitError
from .textutil import is_abs_path

PG_LOCK_GLOBS = ("/run/postgresql/.s.PGSQL.*.lock", "/var/run/postgresql/.s.PGSQL.*.lock")
MONGO_LOCK_ROOTS = ("/data", "/srv", "/persistent", "/var/lib")
MONGO_SCAN_ENTRIES = 5000  # glob matches per pattern before the mongod.lock search gives up
MONGO_SCAN_SECONDS = 3.0  # wall-clock cap of the whole mongod.lock search
MONGO_LOCK_DEPTH = 5  # directories below a root that are searched for mongod.lock
LOCK_PID, LOCK_DATA_DIR, LOCK_PORT, LOCK_SOCKET = 0, 1, 3, 4  # line indexes of a socket lock file
SHORT_FLAG = 2  # length of '-D'
_VERSION = r"[0-9]+(?:\.[0-9]+)?"
_BIN_MAJOR = re.compile(rf"/usr/lib/postgresql/({_VERSION})/bin/postgres\Z")
_ETC_CONF = re.compile(rf"\A/etc/postgresql/({_VERSION})/([A-Za-z0-9_.-]+)/postgresql\.conf\Z")
_DATA_LAYOUT = re.compile(rf"/({_VERSION})/([A-Za-z0-9_.-]+)(?:/data)?/?\Z")
_SS_PID = re.compile(r"pid=([0-9]+)")
_SS_LOCAL = re.compile(r"\A\S*:[0-9]+\Z")


def opt(args: list[str], names: tuple[str, ...]) -> Optional[str]:
    for index, arg in enumerate(args):
        for name in names:
            if arg == name and index + 1 < len(args):
                return args[index + 1]
            if arg.startswith(name + "=") and name.startswith("--"):
                return arg[len(name) + 1 :]
    return None


def parse_mongo_conf(text: str) -> tuple[Optional[int], Optional[str]]:
    port = dbpath = None
    section = ""
    for line in text.splitlines():
        stripped = line.split("#", 1)[0].rstrip()
        if not stripped.strip():
            continue
        ini = re.match(r"\A\s*(port|dbpath)\s*=\s*(\S+)\s*\Z", stripped)
        if ini:
            if ini.group(1) == "port" and ini.group(2).isdigit():
                port = int(ini.group(2))
            elif ini.group(1) == "dbpath":
                dbpath = ini.group(2)
            continue
        if not stripped.startswith((" ", "\t")):
            section = stripped.strip().rstrip(":")
            continue
        item = re.match(r"\A\s+(port|dbPath)\s*:\s*['\"]?([^'\"\s]+)", stripped)
        if item and section == "net" and item.group(1) == "port" and item.group(2).isdigit():
            port = int(item.group(2))
        elif item and section == "storage" and item.group(1) == "dbPath":
            dbpath = item.group(2)
    return port, dbpath


def parse_mongo_logpath(text: str) -> Optional[str]:
    """systemLog.path (YAML) or logpath (ini) of a mongod configuration."""
    section = ""
    for line in text.splitlines():
        stripped = line.split("#", 1)[0].rstrip()
        if not stripped.strip():
            continue
        ini = re.match(r"\A\s*logpath\s*=\s*(\S+)\s*\Z", stripped)
        if ini:
            return ini.group(1)
        if not stripped.startswith((" ", "\t")):
            section = stripped.strip().rstrip(":")
            continue
        item = re.match(r"\A\s+path\s*:\s*['\"]?([^'\"\s]+)", stripped)
        if item and section == "systemLog":
            return item.group(1)
    return None


def _processes(rootfs: RootFS) -> list[tuple[int, list[str]]]:
    found = []
    for path in rootfs.glob("/proc/[0-9]*/cmdline"):
        raw = rootfs.read_text(path, 65536)
        argv = [arg for arg in (raw or "").split("\0") if arg]
        if argv:
            found.append((int(path.split("/")[2]), argv))
    return sorted(found)


def _base(argv0: str) -> str:
    return argv0.rsplit("/", 1)[-1]


@dataclass
class MongoProcess:
    pid: int
    data_dir: Optional[str] = None
    data_source: str = ""
    port: Optional[int] = None
    port_source: str = ""
    scan_complete: bool = True  # False when the mongod.lock search hit its entry cap or deadline


def _mongod_lock_dirs(rootfs: RootFS) -> tuple[dict[int, str], bool]:
    """(pid -> data dir, complete); complete is False when the bounded search stopped early."""
    dirs: dict[int, str] = {}
    deadline = time.monotonic() + MONGO_SCAN_SECONDS
    try:
        for root in MONGO_LOCK_ROOTS:
            for depth in range(MONGO_LOCK_DEPTH):
                pattern = root + "/*" * depth + "/mongod.lock"
                for path in rootfs.glob(pattern, MONGO_SCAN_ENTRIES, deadline):
                    text = (rootfs.read_text(path, 64) or "").strip()
                    if text.isdigit():
                        dirs[int(text)] = path.rsplit("/", 1)[0]
    except ScanLimitError:
        return dirs, False
    return dirs, True


def find_mongod(rootfs: RootFS) -> Optional[MongoProcess]:
    """The first running mongod with --dbpath/--port/--config from its arguments, then mongod.lock."""
    for pid, argv in _processes(rootfs):
        if _base(argv[0]) != "mongod":
            continue
        args, tag = argv[1:], f"mongod[{pid}]"
        proc = MongoProcess(pid)
        dbpath, port = opt(args, ("--dbpath",)), opt(args, ("--port",))
        if dbpath and is_abs_path(dbpath):
            proc.data_dir, proc.data_source = dbpath, f"{tag} --dbpath"
        if port and port.isdigit():
            proc.port, proc.port_source = int(port), f"{tag} --port"
        cfg = opt(args, ("--config", "-f"))
        text = rootfs.read_text(cfg, 65536) if cfg and is_abs_path(cfg) else None
        if text is not None:
            conf_port, conf_dir = parse_mongo_conf(text)
            if proc.port is None and conf_port is not None:
                proc.port, proc.port_source = conf_port, f"{tag} config {cfg}"
            if proc.data_dir is None and conf_dir and is_abs_path(conf_dir):
                proc.data_dir, proc.data_source = conf_dir, f"{tag} config {cfg}"
        if proc.data_dir is None:
            dirs, proc.scan_complete = _mongod_lock_dirs(rootfs)
            locked = dirs.get(pid)
            if locked:
                proc.data_dir, proc.data_source = locked, f"{tag} mongod.lock"
        return proc
    return None


def listener_port(ss_output: str, pid: int) -> Optional[int]:
    """Port of a TCP listener owned by pid in `ss -ltnpH` output."""
    for line in ss_output.splitlines():
        owner = _SS_PID.search(line)
        local = next((field for field in line.split() if _SS_LOCAL.match(field)), "")
        if owner and int(owner.group(1)) == pid and local:
            return int(local.rsplit(":", 1)[-1])
    return None


@dataclass
class PgInstance:
    data_dir: str
    pid: Optional[int] = None
    major: str = ""
    cluster: str = ""
    port: Optional[int] = None
    socket_dir: Optional[str] = None
    source: str = ""

    @property
    def name(self) -> str:
        if self.major and self.cluster:
            return f"{self.major}-{self.cluster}"
        return f"port {self.port}" if self.port else self.data_dir

    @property
    def unit(self) -> str:
        return f"postgresql@{self.name}" if self.major and self.cluster else ""

    def describe(self) -> str:
        return "PG {} · port {} · {} · socket {} ({})".format(
            self.major or "?", self.port or "?", self.data_dir, self.socket_dir or "default", self.source
        )


def _key(data_dir: str) -> str:
    return data_dir.rstrip("/") or "/"


def _setting(args: list[str], name: str) -> Optional[str]:
    long = "--" + name.replace("_", "-") + "="
    for index, arg in enumerate(args):
        if arg == "-c" and index + 1 < len(args) and args[index + 1].startswith(name + "="):
            return args[index + 1][len(name) + 1 :]
        if arg.startswith(("-c" + name + "=", long)):
            return arg.split("=", 1)[1]
    return None


def _lock_problem(rootfs: RootFS, pid: int, data_dir: str) -> str:
    """Why the lock does not confirm a running server, or '' when pid is a postgres process for data_dir."""
    if not rootfs.is_dir(f"/proc/{pid}"):
        return ""  # stale lock of a server that is gone; nothing to report
    argv = [arg for arg in (rootfs.read_text(f"/proc/{pid}/cmdline", 65536) or "").split("\0") if arg]
    name = _base(argv[0]) if argv else (rootfs.read_text(f"/proc/{pid}/comm", 256) or "").strip()
    if name != "postgres":
        return f"lock names pid {pid} for {data_dir}, but that pid is {name or 'not identifiable'}, not postgres"
    served = _pgdata(argv[1:])
    if served and _key(served) != _key(data_dir):
        return f"lock names {data_dir} for pid {pid}, but that postgres serves {served}"
    return ""


def _from_locks(rootfs: RootFS, found: dict[str, PgInstance], problems: list[str]) -> None:
    for pattern in PG_LOCK_GLOBS:
        for path in rootfs.glob(pattern):
            lines = [line.strip() for line in (rootfs.read_text(path, 4096) or "").splitlines()]
            if len(lines) <= LOCK_DATA_DIR or not lines[LOCK_PID].isdigit() or not is_abs_path(lines[LOCK_DATA_DIR]):
                continue
            pid = int(lines[LOCK_PID])
            if not rootfs.is_dir(f"/proc/{pid}"):
                continue  # stale lock of a server that is gone
            problem = _lock_problem(rootfs, pid, lines[LOCK_DATA_DIR])
            if problem:
                if not any(known.endswith(problem) for known in problems):
                    problems.append(f"{path}: {problem}")
                continue
            named = re.search(r"\.s\.PGSQL\.([0-9]+)\.lock\Z", path)
            port = lines[LOCK_PORT] if len(lines) > LOCK_PORT and lines[LOCK_PORT].isdigit() else None
            port = port or (named.group(1) if named else None)
            sock = lines[LOCK_SOCKET] if len(lines) > LOCK_SOCKET and is_abs_path(lines[LOCK_SOCKET]) else None
            inst = found.setdefault(_key(lines[LOCK_DATA_DIR]), PgInstance(lines[LOCK_DATA_DIR]))
            inst.pid = inst.pid or pid
            inst.port = inst.port or (int(port) if port else None)
            inst.socket_dir = inst.socket_dir or sock
            inst.source = "lock file"


def _pgdata(args: list[str]) -> Optional[str]:
    value = opt(args, ("-D", "--pgdata"))
    if value is None:
        value = next((arg[2:] for arg in args if arg.startswith("-D") and len(arg) > SHORT_FLAG), None)
    return value if value and is_abs_path(value) else None


def _from_processes(rootfs: RootFS, found: dict[str, PgInstance]) -> None:
    for pid, argv in _processes(rootfs):
        if _base(argv[0]) != "postgres":
            continue
        args = argv[1:]
        data_dir = _pgdata(args)
        known = next((key for key, inst in found.items() if inst.pid == pid), None)
        if data_dir is None and known is None:
            continue
        inst = found.setdefault(known or _key(data_dir or ""), PgInstance(data_dir or ""))
        inst.pid = inst.pid or pid
        binary = _BIN_MAJOR.search(argv[0])
        inst.major = inst.major or (binary.group(1) if binary else "")
        conf = _setting(args, "config_file")
        etc = _ETC_CONF.match(conf) if conf else None
        if etc:
            inst.major, inst.cluster = etc.group(1), etc.group(2)
        port = _setting(args, "port") or opt(args, ("-p",))
        if inst.port is None and port and port.isdigit():
            inst.port = int(port)
        inst.source = "lock file + process args" if inst.source == "lock file" else "process args"


def _complete(rootfs: RootFS, inst: PgInstance) -> None:
    version = "".join((rootfs.read_text(inst.data_dir + "/PG_VERSION", 64) or "").split())
    if re.fullmatch(_VERSION, version):
        inst.major = version
    if not inst.cluster:
        for conf in rootfs.glob("/etc/postgresql/*/*/postgresql.conf"):
            etc = _ETC_CONF.match(conf)
            text = rootfs.read_text(conf, 65536) or ""
            declared = re.search(r"^\s*data_directory\s*=\s*'([^']+)'", text, re.MULTILINE)
            if etc and declared and _key(declared.group(1)) == _key(inst.data_dir):
                inst.major, inst.cluster = etc.group(1), etc.group(2)
                break
    if not inst.cluster:
        layout = _DATA_LAYOUT.search(inst.data_dir)
        if layout and layout.group(2) != "data" and (not inst.major or layout.group(1) == inst.major):
            inst.major, inst.cluster = layout.group(1), layout.group(2)
    pid_file = (rootfs.read_text(inst.data_dir + "/postmaster.pid", 4096) or "").splitlines()
    if inst.port is None and len(pid_file) > LOCK_PORT and pid_file[LOCK_PORT].strip().isdigit():
        inst.port = int(pid_file[LOCK_PORT].strip())
    if inst.socket_dir is None and len(pid_file) > LOCK_SOCKET and is_abs_path(pid_file[LOCK_SOCKET].strip()):
        inst.socket_dir = pid_file[LOCK_SOCKET].strip()


def find_pg_instances(rootfs: RootFS, problems: Optional[list[str]] = None) -> list[PgInstance]:
    """Every running PostgreSQL cluster, from socket lock files and postgres process arguments.

    A lock that a live pid contradicts is not used; the reason is appended to problems.
    """
    found: dict[str, PgInstance] = {}
    _from_locks(rootfs, found, problems if problems is not None else [])
    _from_processes(rootfs, found)
    instances = [inst for inst in found.values() if inst.data_dir]
    for inst in instances:
        _complete(rootfs, inst)
    return sorted(instances, key=lambda i: (i.major, i.cluster, i.port or 0, i.data_dir))
