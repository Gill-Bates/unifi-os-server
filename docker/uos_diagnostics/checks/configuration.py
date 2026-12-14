#!/usr/bin/env python3
#
# docker/uos_diagnostics/checks/configuration.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Configuration: UUID, version, platform, console model and system_ip."""

import ipaddress
import os
import re
from typing import Optional, Union

from ..context import Context
from ..model import CheckResult, Fact, Section, fail, ok, unknown, warn
from ..rootfs import RootFS

_UUID = re.compile(r"[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}")
MAX_HOSTNAME_LEN = 253  # RFC 1035 limit for a full host name
_LABEL = re.compile(r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?")
_SYSTEM_IP = re.compile(r"^system_ip=\s*(.*\S)?\s*$")
_PACKAGE_FILE = re.compile(r"^unifi_[A-Za-z0-9.+:~_-]+\.deb$")
_CODENAME = re.compile(r"^VERSION_CODENAME=([a-z0-9_-]+)$", re.MULTILINE)
_PACKAGE_STATE = re.compile(r"([a-zA-Z? ]{2,3}) ([0-9A-Za-z.+:~_-]+)")
_DPKG_UPGRADE = re.compile(r"^\S+ \S+ upgrade unifi(?::\S+)? \S+ (\S+)$")
_DPKG_LOG_LIMIT = 4 * 1024 * 1024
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


def _network_package_row(ctx: Context) -> tuple[Union[Fact, CheckResult], Optional[str]]:
    """The dpkg state of the Network package and, when it is fully installed, its version."""
    result = ctx.runner.run(["dpkg-query", "-W", "-f=${db:Status-Abbrev} ${Version}", "unifi"])
    match = _PACKAGE_STATE.fullmatch(result.stdout.strip()) if result.ok else None
    if not match:
        reason = result.reason or (f"exit status {result.rc}" if not result.ok else "unexpected output")
        return unknown("Network package", f"unavailable (dpkg-query failed: {reason})"), None
    state, version = match.group(1).strip(), match.group(2)
    if state == "ii":
        return ok("Network package", f"{state}  {version}"), version
    return (
        fail("Network package", f"{state}  {version} is not fully installed")
        .hint("dpkg did not finish configuring the Network package, typically an interrupted update.")
        .hint("Reinstall the downloaded unifi .deb with apt-get install --reinstall, then run diagnostics again."),
        None,
    )


def _updated_in_place(fs: RootFS, version: str) -> bool:
    """True when the dpkg log shows an upgrade of the Network package to this version."""
    text = fs.read_text("/var/log/dpkg.log", _DPKG_LOG_LIMIT + 1)
    if text is None or len(text) > _DPKG_LOG_LIMIT:
        return False  # without a complete log there is no evidence either way
    return any((match := _DPKG_UPGRADE.match(line)) and match.group(1) == version for line in text.splitlines())


def _network_cache_row(ctx: Context, version: Optional[str]) -> Union[Fact, CheckResult]:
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
    text = f"{action_text}; {shown}"
    if (
        version
        and not any(name.startswith(f"unifi_{version}_") for name in packages)
        and _updated_in_place(fs, version)
    ):
        return (
            warn("Network restore cache", f"{text}; installed version {version} is not cached")
            .hint("Recreating the container would restore the bundled Network version instead of this one.")
            .hint("Reinstall the downloaded unifi .deb with apt-get install --reinstall so it is cached again.")
        )
    return Fact("Network restore cache", text)


def build(ctx: Context) -> Section:
    fs = ctx.rootfs
    package_row, version = _network_package_row(ctx)
    rows = [
        _uuid_row(fs),
        _file_row(fs, "Version file", "/usr/lib/version"),
        _file_row(fs, "Platform", "/usr/lib/platform"),
        _model_row(ctx),
        _system_ip_row(fs),
        package_row,
        _network_cache_row(ctx, version),
    ]
    return Section("Configuration", rows)
