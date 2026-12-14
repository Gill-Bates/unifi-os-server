#!/usr/bin/env python3
#
# tests/python/support.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Simulated container root and stub commands for running the tool without a real container."""

import io
import os
import re
import shutil
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Optional

from uos_diagnostics import cli
from uos_diagnostics import config as config_mod
from uos_diagnostics.context import Context
from uos_diagnostics.probe import Runner
from uos_diagnostics.rootfs import RootFS
from uos_diagnostics.systemd import Systemd

HERE = str(Path(str(Path(__file__).resolve())).parent)
REPO = str(Path(str(Path(HERE).parent)).parent)
DOCKER = str(Path(REPO, "docker"))
if DOCKER not in sys.path:
    sys.path.insert(0, DOCKER)


STUBS = str(Path(HERE, "stubs"))
TOOLS = [
    "bash",
    "sh",
    "env",
    "awk",
    "grep",
    "sed",
    "tail",
    "head",
    "cat",
    "tr",
    "sleep",
    "uname",
    "uptime",
    "dpkg",
    "dpkg-query",
    "date",
    "hostname",
    "cut",
    "sort",
    "rm",
    "seq",
    "mktemp",
    "timeout",
]
UNITS = ["unifi-core", "unifi", "postgresql@14-apps", "rabbitmq-server", "nginx", "systemd-journald"]
DBS = ["ulp-go", "ulp-go-syslog", "ucs-agent", "unifi-directory", "unifi-identity-update"]
VOLUMES = [
    "persistent",
    "var/log",
    "data",
    "srv",
    "var/lib/unifi",
    "var/lib/postgresql",
    "var/lib/mongodb",
    "etc/rabbitmq/ssl",
]
SS = [
    "tcp LISTEN 0 4096 0.0.0.0:443 0.0.0.0:*",
    "tcp LISTEN 0 4096 0.0.0.0:8080 0.0.0.0:*",
    "tcp LISTEN 0 4096 *:8443 *:*",
    "udp UNCONN 0 0 0.0.0.0:3478 0.0.0.0:*",
    "udp UNCONN 0 0 [::]:10003 [::]:*",
    "tcp LISTEN 0 4096 127.0.0.1:27117 0.0.0.0:*",
]
MONGO_UNIT_6X = (
    "[Service]\nUser=unifi\nExecStart=/usr/bin/mongod --port 27117 --dbpath /data/unifi/data/db --bind_ip 127.0.0.1\n"
)


REAL_OWNER = RootFS.owner


class SimRoot:
    """A healthy container below a temporary directory, mutated per test."""

    def __init__(self) -> None:
        self.dir = tempfile.mkdtemp(prefix="uosdiag-")
        self.fx = str(Path(self.dir, "fx"))
        self.owners: dict[str, tuple[int, int]] = {}
        RootFS.owner = self._owner_impl()
        self._build()

    def _owner_impl(self):
        """RootFS.owner that reports the numbers set by chown_sim(); a chown to a foreign uid needs root."""
        owners = self.owners

        def owner(rootfs: RootFS, container_path: str):
            real = REAL_OWNER(rootfs, container_path)
            return owners.get(container_path, real) if real is not None else None

        return owner

    def chown_sim(self, container_path: str, uid: int, gid: int) -> None:
        self.owners[container_path] = (uid, gid)

    # -- construction -----------------------------------------------------
    def write(self, rel: str, text: str = "", mode: Optional[int] = None) -> str:
        path = str(Path(self.fx, rel))
        Path(str(Path(path).parent)).mkdir(parents=True, exist_ok=True)
        with Path(path).open("w", encoding="utf-8") as handle:
            handle.write(text)
        if mode:
            Path(path).chmod(mode)
        return path

    def remove(self, rel: str) -> None:
        path = str(Path(self.fx, rel))
        if Path(path).is_dir():
            shutil.rmtree(path)
        elif Path(path).is_symlink() or Path(path).exists():
            Path(path).unlink()

    def touch(self, rel: str) -> None:
        self.write(rel, "")

    def set_unit(
        self, name: str, state: str = "active", enabled: str = "enabled", restarts: int = 0, cat: Optional[str] = None
    ) -> None:
        self.write("units/" + name, f"state={state}\nenabled={enabled}\nrestarts={restarts}\n")
        if cat is not None:
            self.write(f"units/{name}.cat", cat)

    def add_pg_bin(self, major: str) -> None:
        self.write(f"usr/lib/postgresql/{major}/bin/postgres", "#!/bin/sh\n", 0o755)

    def set_pg_cluster(self, major: str, cluster: str) -> None:
        self.write(f"var/lib/postgresql/{major}/{cluster}/PG_VERSION", major + "\n")

    def set_mounts(self, rels: list[str]) -> None:
        self.write("mountpoints", "".join(str(Path(self.fx, r)) + "\n" for r in rels))

    def journal_lines(self, rel: str, count: int, template: str) -> None:
        self.write(rel, "".join(template.replace("%d", str(i)) + "\n" for i in range(1, count + 1)))

    def add_process(self, pid: int, *argv: str) -> None:
        self.write(f"proc/{pid}/cmdline", "".join(arg + "\0" for arg in argv))

    def set_6024_layout(self) -> None:
        """The layout seen in docker-build 124: two clusters under /data, mongod under /data, stale defaults."""
        for rel in ("var/lib/postgresql/14", "etc/default/postgresql"):
            self.remove(rel)
        self.remove("units/postgresql@14-apps")
        self.add_pg_bin("16")
        for cluster, port, pid in (("apps", 5434, 609), ("main", 5432, 597)):
            data = f"/data/postgresql/14/{cluster}/data"
            self.set_unit(f"postgresql@14-{cluster}")
            self.write(f"{data[1:]}/PG_VERSION", "14\n")
            self.write(f"{data[1:]}/postmaster.pid", f"{pid}\n{data}\n1\n{port}\n/var/run/postgresql\n")
            lock = f"{pid}\n{data}\n1796830139\n{port}\n/var/run/postgresql\n"
            for run in ("run", "var/run"):
                self.write(f"{run}/postgresql/.s.PGSQL.{port}.lock", lock)
            self.add_process(pid, "/usr/lib/postgresql/14/bin/postgres", "-D", data)
            self.write(f"pg/datadir.{port}", data + "\n")
            self.write(f"etc/default/postgresql/14-{cluster}")
        self.write("pg/databases.5434", "postgres\nulp-go\nulp-go-syslog\nucs-agent\n")
        self.write("pg/databases.5432", "postgres\nunifi-directory\nunifi-identity-update\n")
        self.set_unit("unifi-mongodb", cat="[Service]\nUser=unifi\nExecStart=/usr/bin/mongod\n")
        self.write("etc/mongodb.conf", "dbpath=/var/lib/mongodb\n")
        self.add_process(275, "/usr/bin/mongod", "--dbpath", "/data/unifi/data/db")
        self.write(
            "proc/275/status", f"Name:\tmongod\nUid:\t{os.getuid()}\t{os.getuid()}\t{os.getuid()}\t{os.getuid()}\n"
        )
        ss = [line for line in SS if "27117" not in line]
        self.write(
            "ss.out",
            "\n".join([*ss, 'tcp LISTEN 0 4096 127.0.0.1:27117 0.0.0.0:* users:(("mongod",pid=275,fd=9))']) + "\n",
        )

    def _build(self) -> None:
        w = self.write
        for rel in ("proc/self", "proc/1", "sys/fs/cgroup", "ctl", "units", "journal", "pg", "sbin", *tuple(VOLUMES)):
            Path(str(Path(self.fx, rel))).mkdir(parents=True, exist_ok=True)
        w("proc/self/cgroup", "0::/\n")
        w("sys/fs/cgroup/memory.max", "max\n")
        w("sys/fs/cgroup/cgroup.controllers")
        w("proc/meminfo", "MemTotal:        8388608 kB\n")
        w("proc/1/comm", "systemd\n")
        self.add_pg_bin("14")
        self.set_pg_cluster("14", "apps")
        w(
            "var/lib/postgresql/14/apps/postmaster.pid",
            "123\n/var/lib/postgresql/14/apps\n1\n5432\n/var/run/postgresql\n",
        )
        w("etc/default/postgresql/14-apps")
        uid, gid = os.getuid(), os.getgid()
        w(
            "etc/passwd",
            f"root:x:0:0:root:/root:/bin/bash\npostgres:x:{uid}:{gid}:PostgreSQL:/var/lib/postgresql:/bin/bash\n"
            f"unifi:x:{uid}:{gid}:UniFi:/home/unifi:/bin/false\n",
        )
        w("etc/group", f"root:x:0:\npostgres:x:{gid}:\n")
        w("data/uos_uuid", "12345678-1234-5234-8234-123456789abc\n")
        w("usr/lib/version", "6.0.24\n")
        w("usr/lib/platform", "linux-x64\n")
        w("sbin/ubnt-tools", "#!/bin/sh\necho board.shortname=UOS-Server\n", 0o755)
        w("data/unifi/data/system.properties", "system_ip=10.0.0.5\n")
        for unit in UNITS:
            self.set_unit(unit)
        self.set_unit("unifi-mongodb", cat=MONGO_UNIT_6X)
        w("data/unifi/data/db/WiredTiger", "x")
        w("pg/databases", "\n".join(DBS) + "\n")
        w("pg/datadir", "/var/lib/postgresql/14/apps\n")
        w("journal/global")
        w("ss.out", "\n".join(SS) + "\n")
        w("df.default", "20971520\n")
        w("df.map")
        self.set_mounts(VOLUMES)
        w("hc/healthcheck", '#!/bin/sh\ncat "$DIAG_FX/hc/out"\nexit 0\n', 0o755)
        w("hc/out", "CHECK web-ui OK https 200\nCHECK postgres OK ready\nCHECK mongodb OK ready\nRESULT PASS\n")

    # -- running ----------------------------------------------------------
    def path_dir(self, without: tuple[str, ...] = ()) -> str:
        directory = str(Path(self.dir, "path-" + "-".join(without or ("all",))))
        if Path(directory).is_dir():
            return directory
        Path(directory).mkdir(parents=True)
        for name in [entry.name for entry in Path(STUBS).iterdir()]:
            if name not in without:
                Path(str(Path(directory, name))).symlink_to(str(Path(STUBS, name)))
        for name in TOOLS:
            real = shutil.which(name)
            if (
                real
                and name not in without
                and not (Path(str(Path(directory, name))).is_symlink() or Path(str(Path(directory, name))).exists())
            ):
                Path(str(Path(directory, name))).symlink_to(real)
        return directory

    def environ(self, extra: Optional[dict[str, str]] = None, without: tuple[str, ...] = ()) -> dict[str, str]:
        env = {
            "PATH": self.path_dir(without),
            "HOME": self.dir,
            "LC_ALL": "C.UTF-8",
            "TERM": "xterm",
            "DIAG_FX": self.fx,
            "DIAGNOSTICS_ROOT": self.fx,
            "DIAGNOSTICS_HEALTHCHECK": str(Path(self.fx, "hc", "healthcheck")),
            "DIAG_UNIFI_VERSION": "10.1.89-1",
        }
        env.update(extra or {})
        return env

    def run(
        self, extra: Optional[dict[str, str]] = None, without: tuple[str, ...] = (), args: tuple[str, ...] = ()
    ) -> "Result":
        out, err = io.StringIO(), io.StringIO()
        rc = cli.main(list(args), self.environ(extra, without), out, err, isatty=False)
        return Result(rc, out.getvalue(), err.getvalue())

    def cleanup(self) -> None:
        RootFS.owner = REAL_OWNER
        shutil.rmtree(self.dir, ignore_errors=True)


class OutputMissingError(AssertionError):
    def __init__(self, text: str) -> None:
        super().__init__(f"{text!r} not found in output")


class Result:
    def __init__(self, rc: int, out: str, err: str) -> None:
        self.rc, self.out, self.err = rc, out, err

    def counts(self) -> tuple[int, int]:
        fail = re.search(r"Failures\s*:\s*([0-9]+)", self.out)
        warn = re.search(r"Warnings\s*:\s*([0-9]+)", self.out)
        return (int(fail.group(1)), int(warn.group(1))) if fail and warn else (-1, -1)

    def unknowns(self) -> int:
        match = re.search(r"Unknown\s*:\s*([0-9]+)", self.out)
        return int(match.group(1)) if match else -1

    def line_with(self, text: str) -> str:
        for line in self.out.splitlines():
            if text in line:
                return line
        raise OutputMissingError(text)

    def has(self, text: str) -> bool:
        return text in self.out


class SimTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self.sim = SimRoot()
        self.addCleanup(self.sim.cleanup)


class FakeRunner:
    """Scripted stand-in for Runner: the handler maps argv to a ProbeResult; calls are recorded."""

    def __init__(self, handler) -> None:
        self.handler = handler
        self.calls: list[list[str]] = []

    def run(self, argv: list[str], _limit: Optional[int] = None):
        self.calls.append(list(argv))
        return self.handler(argv)


def make_context(sim: "SimRoot", runner=None, extra: Optional[dict[str, str]] = None):
    """Context over the simulated root; a FakeRunner replaces process execution when given."""

    environ = sim.environ(extra)
    cfg = config_mod.load(environ)
    runner = runner or Runner(cfg, environ)
    return Context(cfg, environ, runner, RootFS(cfg.root), Systemd(runner))


def rows_of(section) -> dict[str, object]:
    return {row.label: row for row in section.rows}
