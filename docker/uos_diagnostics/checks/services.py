#!/usr/bin/env python3
#
# docker/uos_diagnostics/checks/services.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""UniFi Services and Supporting Services; one rule for every service list."""

import re
from dataclasses import dataclass
from typing import Optional, Union

from ..context import Context, Environment
from ..detect import NO_CLUSTER, NO_SERVER, SERVER_HINT
from ..hints import unit_hints
from ..model import RESTART_WARN_N, CheckResult, Detail, Fact, Section, Status, fail, na, ok, unknown, warn

UNIFI_UNITS = [
    ("unifi-core", "UniFi Core", True),
    ("unifi", "UniFi Network", True),
    ("ulp-go", "ULP / Protect", False),
    ("ucs-agent", "Credential Server Agent", False),
    ("unifi-directory", "UniFi Directory", False),
    ("unifi-credential-server", "Credential Server", False),
    ("unifi-innerspace", "UniFi Innerspace", False),
    ("unifi-identity-update", "UniFi Identity", False),
]


@dataclass
class ServiceSpec:
    unit: str
    label: str
    required: bool


def analyze_journal(ctx: Context, unit: str) -> list[Detail]:
    result = ctx.runner.run(["journalctl", "-u", unit, "-n", "40", "--no-pager", "--output=short-iso"])
    if not result.ran:
        return [Detail("detail", f"Journal NOT CHECKABLE for {unit} ({result.reason}).")]
    if not result.ok:
        return [Detail("detail", f"Journal NOT CHECKABLE for {unit} ({result.reason}).")]
    if not result.stdout:
        return [Detail("detail", f"No journal data for {unit}.")]
    details = [Detail("detail", "Last journal entries:")]
    details += [Detail("log", line) for line in result.stdout.splitlines()[-15:]]
    details += [Detail("hint", text) for text in unit_hints(unit, result.stdout)]
    return details


def _with_journal(ctx: Context, row: CheckResult, unit: str) -> CheckResult:
    row.details.extend(analyze_journal(ctx, unit))
    return row


def _active_row(ctx: Context, spec: ServiceSpec) -> CheckResult:
    label, unit = spec.label, spec.unit
    count, reason = ctx.systemd.restarts(unit)
    if reason:
        return unknown(label, f"running, restart count unknown ({reason})")
    if count >= RESTART_WARN_N:
        return _with_journal(ctx, warn(label, f"active but restarted {count}x — unstable"), unit)
    return ok(label, "running")


def _inactive_row(ctx: Context, spec: ServiceSpec) -> CheckResult:
    label, unit = spec.label, spec.unit
    enabled, reason = ctx.systemd.is_enabled(unit)
    if spec.required:
        if enabled == "enabled":
            row = fail(label, "inactive but enabled — required service is not running")
        elif enabled == "disabled":
            row = fail(label, "inactive and disabled — required service is disabled")
        else:
            row = fail(label, "inactive (enablement: %s) — required service is not running" % (enabled or "unknown"))
        return _with_journal(ctx, row, unit)
    if enabled in ("disabled", "masked"):
        return CheckResult(Status.NA, label, f"inactive ({enabled})")
    if enabled is None:
        return _with_journal(ctx, unknown(label, f"inactive, enablement unknown ({reason})"), unit)
    if enabled == "enabled":
        return _with_journal(ctx, warn(label, "inactive but enabled"), unit)
    return _with_journal(ctx, warn(label, "inactive (enablement: %s)" % (enabled or "unknown")), unit)


def _state_row(ctx: Context, spec: ServiceSpec, state: str) -> CheckResult:
    label = spec.label
    if state == "active":
        return _active_row(ctx, spec)
    if state == "inactive":
        return _inactive_row(ctx, spec)
    if state == "failed":
        return _with_journal(ctx, fail(label, "FAILED"), spec.unit)
    if state == "activating":
        return warn(label, "still starting (activating)")
    if state == "":
        return unknown(label, "service state unknown (systemctl returned no state)")
    return warn(label, f"unknown state: {state}")


def _service_row(ctx: Context, spec: ServiceSpec) -> tuple[CheckResult, bool]:
    """The row of one unit and whether the remaining units can still be checked."""
    label, unit = spec.label, spec.unit
    probe = ctx.systemd.unit(unit)
    if probe.status == "unknown":
        if not ctx.systemd.reachable:
            return unknown("Services", f"{probe.reason} — unit states not checked"), False
        return unknown(label, f"unit state unknown ({probe.reason})"), True
    if probe.status == "missing":
        row = (
            fail(label, "unit not found — image may be incomplete")
            if spec.required
            else na(label, "not installed (optional component)")
        )
        return row, True
    return _state_row(ctx, spec, probe.state), True


def check_services(ctx: Context, specs: list[ServiceSpec]) -> list[CheckResult]:
    rows: list[CheckResult] = []
    for spec in specs:
        row, proceed = _service_row(ctx, spec)
        rows.append(row)
        if not proceed:
            break
    return rows


def build_unifi(ctx: Context) -> Section:
    ctx.systemd.ensure_reachable()
    specs = [ServiceSpec(*item) for item in UNIFI_UNITS]
    return Section("UniFi Services", check_services(ctx, specs))


def _configured_pg(env: Environment, specs: list[ServiceSpec], rows: list[Union[CheckResult, Fact]]) -> None:
    """Fallback when no PostgreSQL server runs: the instance the config files and cluster directories name."""
    if env.pg:
        specs.append(ServiceSpec(env.pg.unit, "PostgreSQL ({})".format(env.pg.unit.split("@", 1)[1]), True))
    elif env.pg_reason.startswith(NO_CLUSTER):
        rows.append(fail("PostgreSQL", env.pg_reason))
    elif env.pg_reason.startswith(NO_SERVER):
        rows.append(fail("PostgreSQL", env.pg_reason).hint(SERVER_HINT))
    else:
        rows.append(unknown("PostgreSQL", f"version not determinable ({env.pg_reason}) — checks skipped"))


_PACKAGE_VERSION = re.compile(r"\A(?:[0-9]+:)?([0-9]+)")
NETWORK_11_MAJOR = 11


def unifi_network_version(ctx: Context) -> tuple[Optional[int], str]:
    if ctx.unifi_network_version is None:
        result = ctx.runner.run(["dpkg-query", "-W", "-f=${Version}", "unifi"])
        version = _PACKAGE_VERSION.match(result.stdout.strip()) if result.ok else None
        if version:
            ctx.unifi_network_version = (int(version.group(1)), "")
        else:
            reason = result.reason or f"dpkg-query returned no usable version (exit status {result.rc})"
            ctx.unifi_network_version = (None, reason)
    return ctx.unifi_network_version


def build_supporting(ctx: Context) -> Section:
    env = ctx.environment()
    rows: list[Union[CheckResult, Fact]] = []
    specs: list[ServiceSpec] = []
    for inst in env.pg_running:
        if inst.unit:
            specs.append(ServiceSpec(inst.unit, f"PostgreSQL ({inst.name})", True))
        else:
            rows.append(Fact(f"PostgreSQL ({inst.name})", "running, systemd unit not determinable"))
    if not env.pg_running:
        _configured_pg(env, specs, rows)
    major, reason = unifi_network_version(ctx)
    if major is None:
        rows.append(unknown("MongoDB", f"UniFi Network version unknown ({reason}) — MongoDB requirement not checked"))
    elif major < NETWORK_11_MAJOR:
        specs.append(ServiceSpec(env.mongo.unit, "MongoDB", True))
    specs += [ServiceSpec("rabbitmq-server", "RabbitMQ", True), ServiceSpec("nginx", "nginx", True)]
    rows += check_services(ctx, specs)
    return Section("Supporting Services", rows)
