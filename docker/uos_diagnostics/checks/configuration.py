#!/usr/bin/env python3
#
# docker/uos_diagnostics/checks/configuration.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Configuration: UUID, version, platform, console model and system_ip."""

import ipaddress
import os
import re

from ..context import Context
from ..model import CheckResult, Fact, Section, fail, ok, unknown, warn
from ..rootfs import RootFS

_UUID = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}")
MAX_HOSTNAME_LEN = 253  # RFC 1035 limit for a full host name
_LABEL = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?")
_SYSTEM_IP = re.compile(r"^system_ip=\s*(.*\S)?\s*$")
_PACKAGE_FILE = re.compile(r"^unifi_[A-Za-z0-9.+:~_-]+\.deb$")
_CODENAME = re.compile(r"^VERSION_CODENAME=([a-z0-9_-]+)$", re.MULTILINE)
_CACHE_SCAN_LIMIT = 128
_CACHE_DISPLAY_LIMIT = 3


def _valid_host(value: str) -> bool:
    try:
        ipaddress.ip_address(value)
    except ValueError:
        pass
    else:
        return True
    labels = value.split(".")
    if len(value) > MAX_HOSTNAME_LEN or not all(_LABEL.fullmatch(label) for label in labels):
        return False
    return not labels[-1].isdigit()  # a numeric last label is a malformed IPv4 address, not a name


def _uuid_row(fs: RootFS) -> CheckResult:
    uuid = fs.read_text("/data/uos_uuid", 128) if fs.is_file("/data/uos_uuid") else None
    if uuid is None:
        return fail("UOS UUID", "missing").hint("Generated on first boot. Check: docker logs <container>")
    uuid = uuid.strip()
    return ok("UOS UUID", uuid) if _UUID.fullmatch(uuid) else fail("UOS UUID", f"invalid format: {uuid}")


def _file_row(fs: RootFS, label: str, path: str) -> CheckResult:
    text = fs.read_text(path, 4096) if fs.is_file(path) else None
    return ok(label, text.strip()) if text and text.strip() else fail(label, "missing or empty")


def _model_row(ctx: Context) -> CheckResult:
    fs = ctx.rootfs
    if not fs.is_executable("/sbin/ubnt-tools"):
        return unknown("Console model", "ubnt-tools not present — skipped")
    result = ctx.runner.run([fs.path("/sbin/ubnt-tools"), "id"], ctx.config.long_timeout)
    model = ""
    if result.ran:
        for line in result.stdout.splitlines():
            parts = line.split("=")
            if parts[0] == "board.shortname":
                model = parts[1] if len(parts) > 1 else ""
                break
    if not result.ok:
        return unknown("Console model", "ubnt-tools id failed (%s)" % (result.reason or f"exit status {result.rc}"))
    if model:
        return ok("Console model", model)
    return (
        fail("Console model", "unresolved — unifi-core cannot start")
        .hint("unifi-core aborts with 'Unsupported console model' and crash-loops.")
        .hint("ubnt-tools found no model; inspect /usr/lib/app_model and /usr/lib/product_name.")
    )


def _system_ip_row(fs: RootFS) -> CheckResult:
    text = (
        fs.read_text("/data/unifi/data/system.properties", 65536)
        if fs.is_file("/data/unifi/data/system.properties")
        else None
    )
    if text is None:
        return warn("system_ip", "system.properties missing").hint(
            "Devices cannot adopt without system_ip. Set UOS_SYSTEM_IP in compose."
        )
    values = [(m.group(1) or "") for m in (_SYSTEM_IP.match(line) for line in text.splitlines()) if m]
    value = values[-1] if values else ""
    if not value:
        return warn("system_ip", "not set in system.properties").hint(
            "Set UOS_SYSTEM_IP in docker-compose.yaml for device adoption."
        )
    if not _valid_host(value):
        return warn(
            "system_ip",
            f"invalid value in system.properties ({len(value)} characters, not an IP address or hostname)",
        ).hint("Set UOS_SYSTEM_IP in docker-compose.yaml for device adoption.")
    if len(values) > 1:
        return ok("system_ip", f"{value} (key defined multiple times, last value used)")
    return ok("system_ip", value)


def _network_package_row(ctx: Context) -> Fact:
    result = ctx.runner.run(["dpkg-query", "-W", "-f=${db:Status-Abbrev} ${Version}", "unifi"])
    text = result.stdout.strip()
    if not result.ok or not re.fullmatch(r"[a-zA-Z? ]{2,3} [0-9A-Za-z.+:~_-]+", text):
        return Fact("Network package", "unavailable")
    return Fact("Network package", text)


def _network_cache_row(ctx: Context) -> Fact:
    fs = ctx.rootfs
    release = fs.read_text("/etc/os-release", 4096) or ""
    codename = _CODENAME.search(release)
    if not codename:
        return Fact("Network restore cache", "unavailable (OS codename unknown)")
    base = f"/persistent/dpkg/{codename.group(1)}"
    action = fs.read_text(f"{base}/actions/unifi", 64)
    if action is None:
        action_text = "action unavailable"
    else:
        value = action.strip()
        action_text = f"action={value}" if value in {"install", "unpack", "remove", "purge"} else "action unknown"
    packages = []
    try:
        with os.scandir(fs.path(f"{base}/packages")) as entries:
            for index, entry in enumerate(entries):
                if index == _CACHE_SCAN_LIMIT:
                    return Fact("Network restore cache", f"{action_text}; package listing truncated")
                if _PACKAGE_FILE.fullmatch(entry.name) and entry.is_file(follow_symlinks=False):
                    packages.append(entry.name)
    except OSError:
        return Fact("Network restore cache", f"{action_text}; packages unavailable")
    shown = ", ".join(sorted(packages)[:_CACHE_DISPLAY_LIMIT]) if packages else "no cached unifi package"
    if len(packages) > _CACHE_DISPLAY_LIMIT:
        shown += ", ..."
    return Fact("Network restore cache", f"{action_text}; {shown}")


def build(ctx: Context) -> Section:
    fs = ctx.rootfs
    rows = [
        _uuid_row(fs),
        _file_row(fs, "Version file", "/usr/lib/version"),
        _file_row(fs, "Platform", "/usr/lib/platform"),
        _model_row(ctx),
        _system_ip_row(fs),
        _network_package_row(ctx),
        _network_cache_row(ctx),
    ]
    return Section("Configuration", rows)
