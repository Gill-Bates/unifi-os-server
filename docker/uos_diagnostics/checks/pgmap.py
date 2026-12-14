#!/usr/bin/env python3
#
# docker/uos_diagnostics/checks/pgmap.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Which PostgreSQL cluster a component uses. systemd dependencies and SQL connections are separate evidence."""

import re
from dataclasses import dataclass, field
from typing import Optional

from ..context import Context
from ..model import CheckResult, Fact, Section, fail, ok, unknown
from ..running import PgInstance
from .postgresql import REQUIRED_DBS

TITLE = "PostgreSQL Service Mapping"
COMPONENTS = (
    "unifi-core",
    "ulp-go",
    "ucs-agent",
    "unifi-directory",
    "unifi-credential-server",
    "unifi-identity-update",
)
PROPS = ("After", "Requires", "BindsTo", "Wants", "PartOf", "ActiveState", "MainPID", "ControlGroup")
KIND_ORDER = ("Requires", "BindsTo", "Wants", "PartOf", "After")
STRONG = ("Requires", "BindsTo")
SS_TCP_FIELDS = 5  # state, recv-q, send-q, local, peer
SS_UNIX_FIELDS = 8  # netid, state, recv-q, send-q, local, inode, peer, peer inode
PROC_TCP_FIELDS = 10  # up to the inode column
_UNIT_REF = re.compile(r"\Apostgresql@([0-9]+(?:\.[0-9]+)?-[A-Za-z0-9_.-]+?)(?:\.service)?\Z")
_PIDS = re.compile(r"pid=([0-9]+)")
_LOCAL_HOSTS = ("localhost", "127.0.0.1", "::1")
_LOOPBACK = ("127.0.0.1", "[::1]", "::1", "[::ffff:127.0.0.1]")
_PROC_LOOPBACK = ("0100007F", "00000000000000000000000001000000")


@dataclass
class Evidence:
    kind: str  # "connection" | "setting"
    text: str


@dataclass
class Component:
    unit: str
    active: bool
    pids: set[int]
    refs: dict[str, list[str]] = field(default_factory=dict)  # cluster name -> property names


def _needed_databases(unit: str) -> list[str]:
    names = [name for name, owner in REQUIRED_DBS if owner == unit]
    return names + ([unit] if unit == "unifi-identity-update" else [])


def _read_component(ctx: Context, unit: str) -> tuple[Optional[Component], str]:
    probe = ctx.systemd.unit(unit)
    if probe.status == "missing":
        return None, ""
    if probe.status == "unknown":
        return None, probe.reason
    props, reason = ctx.systemd.properties(unit, PROPS)
    if reason:
        return None, reason
    refs: dict[str, list[str]] = {}
    for kind in KIND_ORDER:
        for token in props.get(kind, "").split():
            match = _UNIT_REF.match(token)
            if match:
                refs.setdefault(match.group(1), []).append(kind)
    pids = {int(props["MainPID"])} if props.get("MainPID", "0").isdigit() and int(props["MainPID"]) else set()
    group = props.get("ControlGroup", "")
    if group.startswith("/"):
        procs = ctx.rootfs.read_text(f"/sys/fs/cgroup{group}/cgroup.procs", 65536) or ""
        pids |= {int(item) for item in procs.split() if item.isdigit()}
    return Component(unit, props.get("ActiveState") == "active", pids, refs), ""


def _by_port(clusters: list[PgInstance]) -> dict[int, PgInstance]:
    """Clusters by port; a port shared by several clusters identifies none of them."""
    ports = [inst.port for inst in clusters if inst.port]
    return {inst.port: inst for inst in clusters if inst.port and ports.count(inst.port) == 1}


def _serves_socket(inst: PgInstance, clusters: list[PgInstance], served: str) -> bool:
    if not inst.port or not served.endswith(f"/.s.PGSQL.{inst.port}"):
        return False
    if sum(1 for other in clusters if other.port == inst.port) == 1:
        return True
    return inst.socket_dir is not None and served == f"{inst.socket_dir.rstrip('/')}/.s.PGSQL.{inst.port}"


def _tcp_ss(ctx: Context, pids: set[int], clusters: list[PgInstance]) -> Optional[dict[str, Evidence]]:
    result = ctx.runner.run(["ss", "-tnpH"])
    if not result.ok:
        return None
    found: dict[str, Evidence] = {}
    ports = _by_port(clusters)
    for line in result.stdout.splitlines():
        fields = line.split()
        if len(fields) < SS_TCP_FIELDS or fields[0] != "ESTAB":
            continue
        owners = {int(pid) for pid in _PIDS.findall(line)}
        host, _, port = fields[4].rpartition(":")
        inst = ports.get(int(port)) if port.isdigit() else None
        if inst and owners & pids and host in _LOOPBACK:
            text = f"established TCP connection of pid {min(owners & pids)} to {fields[4]} (ss -tnp)"
            found[inst.name] = Evidence("connection", text)
    return found


def _unix_ss(ctx: Context, pids: set[int], clusters: list[PgInstance]) -> Optional[dict[str, Evidence]]:
    result = ctx.runner.run(["ss", "-xnpH"])
    if not result.ok:
        return None
    rows = [line.split() for line in result.stdout.splitlines()]
    rows = [fields for fields in rows if len(fields) >= SS_UNIX_FIELDS]
    server_of = {fields[5]: fields[4] for fields in rows}
    found: dict[str, Evidence] = {}
    for fields in rows:
        users = " ".join(fields[8:])
        owners = {int(pid) for pid in _PIDS.findall(users)}
        served = server_of.get(fields[7], "")
        for inst in clusters:
            if owners & pids and _serves_socket(inst, clusters, served):
                text = f"connected unix socket of pid {min(owners & pids)} to {served} (ss -xp)"
                found[inst.name] = Evidence("connection", text)
    return found


def _tcp_proc(ctx: Context, pids: set[int], clusters: list[PgInstance]) -> dict[str, Evidence]:
    """Established loopback TCP connections of the pids, from /proc; only what is readable counts."""
    inodes: dict[str, int] = {}
    for pid in pids:
        for fd in ctx.rootfs.glob(f"/proc/{pid}/fd/*"):
            target = ctx.rootfs.readlink(fd) or ""
            if target.startswith("socket:["):
                inodes[target[8:-1]] = pid
    ports = _by_port(clusters)
    found: dict[str, Evidence] = {}
    for table in ("/proc/net/tcp", "/proc/net/tcp6"):
        for line in (ctx.rootfs.read_text(table, 1048576) or "").splitlines()[1:]:
            fields = line.split()
            if len(fields) < PROC_TCP_FIELDS or fields[3] != "01" or fields[9] not in inodes:
                continue
            host, _, port = fields[2].partition(":")
            inst = ports.get(int(port, 16)) if port else None
            if inst and host in _PROC_LOOPBACK:
                text = f"established TCP connection of pid {inodes[fields[9]]} to port {inst.port} (/proc/net)"
                found[inst.name] = Evidence("connection", text)
    return found


def _settings(ctx: Context, pids: set[int], clusters: list[PgInstance]) -> dict[str, Evidence]:
    """PGPORT in the environment of a service process names the port its client connects to."""
    ports = _by_port(clusters)
    found: dict[str, Evidence] = {}
    for pid in sorted(pids):
        env = dict(
            item.partition("=")[::2] for item in (ctx.rootfs.read_text(f"/proc/{pid}/environ", 65536) or "").split("\0")
        )
        host, value = env.get("PGHOST", ""), env.get("PGPORT", "")
        if host and not host.startswith("/") and host not in _LOCAL_HOSTS:
            continue  # the client talks to another server; the local cluster on that port is not its target
        inst = ports.get(int(value)) if value.isdigit() else None
        if inst:
            found[inst.name] = Evidence("setting", f"PGPORT={value} in the environment of pid {pid}")
    return found


def collect_evidence(ctx: Context, pids: set[int], clusters: list[PgInstance]) -> dict[str, Evidence]:
    """Strong evidence per cluster name: an established connection, or a readable connection setting."""
    if not pids or not clusters:
        return {}
    found = _settings(ctx, pids, clusters)
    tcp, unix = _tcp_ss(ctx, pids, clusters), _unix_ss(ctx, pids, clusters)
    found.update(tcp if tcp is not None else _tcp_proc(ctx, pids, clusters))
    found.update(unix or {})
    return found


def _kinds(kinds: list[str]) -> str:
    strong = [kind for kind in kinds if kind in STRONG]
    if strong:
        return "dependency ({})".format(", ".join(kinds))
    if kinds == ["After"]:
        return "ordering only (After)"
    return "{} (no hard dependency)".format(", ".join(kinds))


def _cluster_row(ctx: Context, comp: Component, cluster: str, proof: Optional[Evidence]) -> list[CheckResult]:
    label = f"{comp.unit} → {cluster}"
    kinds = comp.refs.get(cluster, [])
    systemd_text = f"systemd: {_kinds(kinds)} on postgresql@{cluster}" if kinds else "no systemd reference"
    rows: list[CheckResult] = []
    if comp.active and any(kind in STRONG for kind in kinds):
        active, reason = ctx.systemd.is_active_quiet(f"postgresql@{cluster}")
        if active is False:
            rows.append(fail(label, f"{comp.unit} runs, but postgresql@{cluster} is not running ({systemd_text})"))
        elif active is None:
            rows.append(unknown(label, f"state of postgresql@{cluster} unknown ({reason}); {systemd_text}"))
    if proof is None:
        if not rows:
            rows.append(unknown(label, f"SQL connection not proven; {systemd_text}"))
        return rows
    present = ctx.pg_databases.get(cluster)
    needed = _needed_databases(comp.unit)
    proven = f"{proof.kind} proven: {proof.text}"
    if present is None:
        rows.append(unknown(label, f"{proven}; databases of {cluster} not readable"))
    elif [name for name in needed if name not in present]:
        missing = ", ".join(name for name in needed if name not in present)
        rows.append(fail(label, f"database {missing} is missing in cluster {cluster} ({proven})"))
    else:
        rows.append(ok(label, f"uses cluster {cluster} ({proven}); {systemd_text}"))
    return rows


def build(ctx: Context) -> Section:
    ctx.systemd.ensure_reachable()
    if not ctx.systemd.reachable:
        return Section(TITLE, [unknown("Mapping", f"{ctx.systemd.reason} — service mapping not checked")])
    clusters = ctx.environment().pg_running
    rows: list = []
    unmapped = []
    for unit in COMPONENTS:
        comp, reason = _read_component(ctx, unit)
        if reason:
            rows.append(unknown(unit, f"unit properties not readable ({reason})"))
            continue
        if comp is None:
            continue
        evidence = collect_evidence(ctx, comp.pids, clusters) if comp.active else {}
        if len(clusters) > 1 and comp.active and _needed_databases(unit) and not evidence and not comp.refs:
            unmapped.append(unit)
        for cluster in sorted(set(comp.refs) | set(evidence)):
            rows.extend(_cluster_row(ctx, comp, cluster, evidence.get(cluster)))
    if rows and unmapped:
        rows.append(unknown("Unmapped components", f"SQL connection not proven for {', '.join(unmapped)}"))
    if not rows and len(clusters) > 1:
        rows.append(unknown("Mapping", f"{len(clusters)} clusters run and no component is proven to use one"))
    elif not rows:
        rows.append(Fact("Mapping", "no component references a PostgreSQL cluster"))
    return Section(TITLE, rows)
