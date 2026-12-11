#!/usr/bin/env python3
#
# docker/uos_diagnostics/context.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Run context passed explicitly to every check; no module-level state."""

from collections.abc import Mapping
from dataclasses import dataclass, field
from typing import Optional

from .config import Config
from .detect import MongoInfo, PgConnection, PgSelection, detect_mongo, pg_connection, select_pg
from .probe import Runner
from .rootfs import RootFS
from .running import PgInstance, find_pg_instances, listener_port
from .systemd import Systemd

VOLUMES = [
    ("/persistent", "Persistent config"),
    ("/var/log", "Log files"),
    ("/data", "Application data"),
    ("/srv", "Srv data"),
    ("/var/lib/unifi", "UniFi data"),
    ("/var/lib/postgresql", "PostgreSQL data"),
    ("/var/lib/mongodb", "MongoDB data"),
    ("/etc/rabbitmq/ssl", "RabbitMQ SSL certs"),
]


@dataclass
class Environment:
    mongo: MongoInfo
    pg: Optional[PgSelection]
    pg_reason: str
    pg_conn: Optional[PgConnection]
    pg_running: list[PgInstance] = field(default_factory=list)
    pg_problems: list[str] = field(default_factory=list)


class Context:
    def __init__(
        self, config: Config, environ: Mapping[str, str], runner: Runner, rootfs: RootFS, systemd: Systemd
    ) -> None:
        self.config = config
        self.environ = environ
        self.runner = runner
        self.rootfs = rootfs
        self.systemd = systemd
        self.volume_state: dict[str, str] = {}
        self.pg_databases: dict[str, set[str]] = {}  # cluster name -> databases, filled by the postgresql section
        self._env: Optional[Environment] = None
        self.unifi_network_version: Optional[tuple[Optional[int], str]] = None

    def environment(self) -> Environment:
        if self._env is None:
            self.systemd.ensure_reachable()
            mongo = detect_mongo(self.rootfs, self.systemd)
            if mongo.pid and not mongo.port_source.startswith("mongod["):
                listing = self.runner.run(["ss", "-ltnpH"])
                port = listener_port(listing.stdout, mongo.pid) if listing.ok else None
                if port:
                    mongo.port, mongo.port_source = port, f"listener of mongod[{mongo.pid}]"
            problems: list[str] = []
            running = find_pg_instances(self.rootfs, problems)
            if running:
                self._env = Environment(mongo, None, "", None, running, problems)
            else:
                sel, reason = select_pg(self.rootfs, lambda unit: self.systemd.is_active_quiet(unit)[0])
                conn = pg_connection(self.rootfs, sel) if sel else None
                self._env = Environment(mongo, sel, reason, conn, [], problems)
        return self._env
