#!/usr/bin/env python3
#
# docker/uos_diagnostics/hints.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Journal signatures: observation, possible cause, next step.

The first matching primary signature wins per unit; restart hints may be added.
"""

import re

from .model import RESTART_WARN_N

OOM_REGEX = (
    "oom-kill|oom_reaper|Out of memory: (Kill|Killed) process|A process of this unit has been killed by the OOM killer"
)
ABRT_REGEX = r"status=6/ABRT"
SEGV_REGEX = r"status=11/SEGV"
EACCES_REGEX = r"permission denied|EACCES"
BIND_REGEX = r"bind\(\) failed|Address already in use|EADDRINUSE"
REFUSED_REGEX = r"connection refused|ECONNREFUSED"
NOISE = re.compile(r"^-- |systemd-gpt-auto-generator|smartd\[")
ERR_CLASS = re.compile(
    "|".join((OOM_REGEX, ABRT_REGEX, SEGV_REGEX, EACCES_REGEX, BIND_REGEX, REFUSED_REGEX))
    + r"|Failed with result|Scheduled restart job, restart counter is at",
    re.IGNORECASE,
)
# Known conditions that do not stop the service: shown as information with hints, never counted as a warning.
INFO_CLASSES = (
    (
        re.compile(r"Could not mount tmpfs", re.IGNORECASE),
        (
            "Seen: a service could not mount a tmpfs. The service keeps running; the readiness check above decides.",
            "Possible cause: the container lacks the privilege to mount filesystems, so the directory stays on disk.",
            "Next: ignore it while Functional Health is green; otherwise read 'journalctl -u unifi -n 50'.",
        ),
    ),
    (
        # Only the exact UnknownState signature of networkd-dispatcher; other entries of it stay unclassified.
        re.compile(
            r"networkd-dispatcher(?:\[[0-9]+\])?: (?:ERROR:Unknown state for interface .*operational='-'"
            r"|(?:[A-Za-z_.]*\.)?UnknownState: -\s*$)",
            re.IGNORECASE | re.MULTILINE,
        ),
        (
            "Seen: networkd-dispatcher reports an interface with operational state '-' (administrative 'unmanaged').",
            "Possible cause: a container interface that systemd-networkd does not manage; no service depends on it.",
            "Next: no action needed. Other networkd-dispatcher entries and all other tracebacks stay listed above.",
        ),
    ),
)
_COUNTER = re.compile(r"restart counter is at ([0-9]+)")
_LOOP_UNIT = re.compile(r".*\s(\S+\.service): Scheduled restart job, restart counter is at", re.MULTILINE)


def _has(pattern: str, text: str) -> bool:
    return re.search(pattern, text, re.IGNORECASE) is not None


def unit_hints(unit: str, log: str) -> list[str]:
    hints: list[str] = []
    if re.search(ABRT_REGEX, log):
        hints = [
            "Seen: SIGABRT (status=6), the service aborted; the signal does not show why.",
            "Next: read the journal above. Do not delete service state; if recovery needs",
            "it, follow that service's procedure on a backed-up copy.",
        ]
    elif re.search(SEGV_REGEX, log):
        hints = [
            "Seen: SIGSEGV (status=11), an invalid memory access.",
            "Next: check for a newer upstream UniFi OS release.",
        ]
    elif _has(OOM_REGEX, log):
        hints = [
            "Seen: OOM-kill messages. Possible cause: the container memory limit is too low.",
            "Next: run 'docker stats', then review the memory limit in docker-compose.yaml.",
        ]
    elif _has(r"epmd|erlang|beam\.smp", log):
        if unit == "rabbitmq-server":
            hints = [
                "RabbitMQ/Erlang crash — the signature alone does not show the cause.",
                "Read the concrete RabbitMQ error above; check free disk space and the",
                "ownership of /var/lib/rabbitmq before changing anything.",
                "Manual escalation only, if mnesia state is the proven cause: stop the service,",
                "back up /var/lib/rabbitmq/mnesia (cp -a) and keep it so it can be restored.",
            ]
        else:
            hints = [f"Seen: Erlang/BEAM crash in {unit}. Next: read the service log for the error."]
    elif _has(EACCES_REGEX, log):
        hints = [
            "Seen: permission denied. Possible cause: volume ownership.",
            "Next: docker exec <container> ls -la /var/lib/ /data/",
        ]
    elif _has(BIND_REGEX, log):
        hints = [
            "Seen: bind failure. Possible cause: another process holds the socket.",
            "Next: docker exec <container> ss -tlnp",
        ]
    elif _has(REFUSED_REGEX + r"|could not connect to server", log):
        hints = [
            "Seen: connection refused. Possible cause: a database is not running.",
            "Next: systemctl status 'postgresql@*' unifi-mongodb mongodb",
        ]
    elif _has(r"certificate.*error|tls handshake|ssl.*error|x509", log):
        hints = [
            "Seen: TLS/certificate error. Next: check the cert files in",
            "/etc/rabbitmq/ssl/  and  /data/unifi-core/config/http/",
        ]
    counters = _COUNTER.findall(log)
    if counters and int(counters[-1]) >= RESTART_WARN_N:
        hints += [
            f"Crash loop: service has restarted {counters[-1]} times.",
            "Possible causes: missing config, port conflict, OOM, or corrupt data.",
        ]
    return hints


def global_hints(errors: str) -> list[str]:
    """Hints for the system-wide error block; each signature is checked on its own."""
    hints: list[str] = []
    for unit in sorted(set(_LOOP_UNIT.findall(errors))):
        counters: list[str] = []
        for line in errors.splitlines():
            if unit + ": Scheduled restart job" in line:
                counters += _COUNTER.findall(line)
        if not counters or int(counters[-1]) < RESTART_WARN_N:
            continue
        hints.append(f"Crash loop: {unit} has restarted {counters[-1]}x. Next: journalctl -u {unit} -n 50")
    if re.search(r"Failed with result", errors):
        hints.append("A unit failed (Failed with result). Cause not shown here. Next: systemctl --failed")
    if _has(OOM_REGEX, errors):
        hints.append("OOM kill detected — possible cause: container memory limit too low. Next: docker stats")
    if _has(ABRT_REGEX, errors):
        hints.append(
            "SIGABRT detected — a service aborted; the signal does not show why. Next: read that unit's journal."
        )
    if _has(SEGV_REGEX, errors):
        hints.append("SIGSEGV detected — invalid memory access. Next: check for a newer release of this image.")
    if _has(EACCES_REGEX, errors):
        hints.append("Permission denied — possible cause: volume ownership. Next: ls -la /var/lib/ /data/")
    if _has(BIND_REGEX, errors):
        hints.append(
            "Port conflict inside container — possible cause: a second process holds the socket. Next: ss -tlnp"
        )
    if _has(REFUSED_REGEX, errors):
        hints.append(
            "Connection refused — possible cause: a dependency is not ready. "
            "Next: re-run diagnostics once services settled."
        )
    return hints


def info_hints(errors: str) -> list[str]:
    """Hints for known non-fatal conditions in the system-wide error block."""
    return [line for pattern, hints in INFO_CLASSES if pattern.search(errors) for line in hints]
