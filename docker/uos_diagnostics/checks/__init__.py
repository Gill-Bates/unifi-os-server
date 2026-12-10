#!/usr/bin/env python3
#
# docker/uos_diagnostics/checks/__init__.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Ordered section builders; each is build(ctx) -> Section."""

from typing import Callable

from . import (
    configuration,
    environment,
    health,
    journal,
    listeners,
    ownership,
    pgmap,
    postgresql,
    resources,
    services,
    startlimit,
    system,
    volumes,
)

BUILDERS: list[tuple[str, Callable]] = [
    ("health", health.build),
    ("environment", environment.build),
    ("resources", resources.build),
    ("system", system.build),
    ("unifi-services", services.build_unifi),
    ("supporting-services", services.build_supporting),
    ("postgresql", postgresql.build),
    ("pg-mapping", pgmap.build),
    ("start-limits", startlimit.build),
    ("listeners", listeners.build),
    ("volumes", volumes.build),
    ("ownership", ownership.build),
    ("configuration", configuration.build),
    ("journal", journal.build),
]
