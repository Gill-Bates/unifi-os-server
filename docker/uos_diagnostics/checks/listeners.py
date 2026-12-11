#!/usr/bin/env python3
#
# docker/uos_diagnostics/checks/listeners.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Network listeners; a green row only shows that the container listens."""

from ..context import Context
from ..model import Section, fail, ok, unknown
from .services import NETWORK_11_MAJOR, unifi_network_version

PORTS = [
    ("tcp", 443, "Web UI / HTTPS (host→11443)"),
    ("tcp", 8080, "Device Inform"),
    ("tcp", 8443, "UniFi Network API"),
    ("udp", 3478, "STUN — device adoption"),
    ("udp", 10003, "Device discovery"),
]


LOCAL_ADDRESS_FIELD = 4  # column of the local address in `ss -ltn` output


def _listening(output: str, proto: str, port: int) -> bool:
    for line in output.splitlines():
        fields = line.split()
        if (
            len(fields) > LOCAL_ADDRESS_FIELD
            and fields[0] == proto
            and fields[LOCAL_ADDRESS_FIELD].rsplit(":", 1)[-1] == str(port)
        ):
            return True
    return False


def build(ctx: Context) -> Section:
    result = ctx.runner.run(["ss", "-tulnH"])
    if not result.ok:
        return Section(
            "Network Listeners",
            [
                unknown(
                    "Listeners",
                    "ss failed (%s) — listening ports unknown" % (result.reason or f"exit status {result.rc}"),
                )
            ],
        )
    rows = []
    for proto, port, label in PORTS:
        if _listening(result.stdout, proto, port):
            rows.append(ok(f"{port}/{proto}", label))
        else:
            rows.append(
                fail(f"{port}/{proto}", f"NOT listening — {label}")
                .hint("Check which service owns this port and review its journal.")
                .hint("If listening: verify host firewall and 'ports:' mapping in docker-compose.yaml.")
            )
    major, reason = unifi_network_version(ctx)
    if major is None:
        rows.append(
            unknown(
                "MongoDB (internal)",
                f"UniFi Network version unknown ({reason}) — listener requirement not checked",
            )
        )
    elif major < NETWORK_11_MAJOR:
        mongo = ctx.environment().mongo
        if not mongo.port:
            rows.append(unknown("MongoDB (internal)", "listener port not detected — not checkable"))
        elif mongo.pid or mongo.unit_found:
            probe = ctx.systemd.unit(mongo.unit)
            if mongo.pid or (probe.status == "found" and probe.state == "active"):
                label = f"MongoDB (internal, detected from {mongo.port_source})"
                state = "mongod is running" if mongo.pid else f"unit {mongo.unit} is active"
                if _listening(result.stdout, "tcp", mongo.port):
                    rows.append(ok(f"{mongo.port}/tcp", label))
                else:
                    rows.append(
                        fail(f"{mongo.port}/tcp", f"NOT listening — {label}; {state}").hint(
                            f"Check the MongoDB journal: journalctl -u {mongo.unit}"
                        )
                    )
    return Section("Network Listeners", rows)
