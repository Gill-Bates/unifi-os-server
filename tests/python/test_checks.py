#!/usr/bin/env python3
#
# tests/python/test_checks.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Section rules from the mapping tables of the design: resources, system, services, volumes, config, journal."""

import unittest
from pathlib import Path

import support
from support import SimTestCase
from uos_diagnostics import config as config_mod
from uos_diagnostics.checks import listeners, ownership, services, startlimit, volumes
from uos_diagnostics.checks.journal import FULL_VIEW, JOURNAL_WINDOW_MIN
from uos_diagnostics.model import Status
from uos_diagnostics.probe import TIMEOUT, ProbeResult, Runner


class ResourcesTest(SimTestCase):
    def test_ram_thresholds(self):
        cases = [
            (1048576, "✖", "below official minimum of 2048 MB", (1, 0)),
            (2621440, "⚠", "OOM-prone under load", (0, 1)),
            (8388608, "✔", "8192 MB (host total, no container limit set)", (0, 0)),
        ]
        for kb, icon, text, counts in cases:
            with self.subTest(kb=kb):
                self.sim.write("proc/meminfo", f"MemTotal: {kb} kB\n")
                result = self.sim.run()
                self.assertTrue(result.line_with(text) and result.line_with(" RAM ").lstrip().startswith(icon))
                self.assertEqual(result.counts(), counts)

    def test_cgroup_limit_wins_over_host_total(self):
        self.sim.write("sys/fs/cgroup/memory.max", str(1024 * 1024 * 1024) + "\n")
        result = self.sim.run()
        self.assertIn("1024 MB (container limit)", result.line_with(" RAM "))
        self.assertEqual(result.counts()[0], 1)

    def test_unreadable_memory_is_unknown(self):
        self.sim.write("sys/fs/cgroup/memory.max", "garbage\n")
        result = self.sim.run()
        self.assertIn("NOT CHECKABLE — memory size unknown (memory.max='garbage'", result.line_with(" RAM "))
        self.assertEqual((*result.counts(), result.unknowns()), (0, 0, 1))

    def test_missing_memory_max_is_unknown_not_unlimited(self):
        self.sim.remove("sys/fs/cgroup/memory.max")
        result = self.sim.run()
        self.assertIn("container memory limit unknown", result.line_with(" RAM "))
        self.assertTrue(result.line_with(" RAM ").lstrip().startswith("?"))

    def test_disk_thresholds(self):
        for kb, status in ((1024 * 1024, "✖"), (5 * 1024 * 1024, "✔"), (20 * 1024 * 1024, "✔")):
            with self.subTest(kb=kb):
                self.sim.write("df.default", f"{kb}\n")
                self.sim.write("df.map", "")
                line = self.sim.run(extra={"DIAGNOSTICS_DATA_DIR": "/data-dir"}).line_with(" Disk ")
                self.assertTrue(line.lstrip().startswith(status))

    def test_df_failure_is_unknown(self):
        self.sim.touch("df.fail")
        result = self.sim.run()
        self.assertIn("NOT CHECKABLE — free space on", result.line_with(" Disk "))

    def test_invalid_environment_values_warn_and_fall_back(self):
        result = self.sim.run(
            extra={
                "DIAGNOSTICS_WARN_RAM_MB": "abc",
                "DIAGNOSTICS_QUERY_TIMEOUT": "0",
                "DIAGNOSTICS_DATA_DIR": "relative",
            }
        )
        self.assertIn("invalid value 'abc' (expected an integer from 1 to 4194304) — using default 3072", result.out)
        self.assertIn("using default 5", result.out)
        self.assertIn("DIAGNOSTICS_DATA_DIR", result.out)
        self.assertEqual(result.counts(), (0, 3))

    def test_invalid_root_falls_back_to_real_root_with_warning(self):
        result = self.sim.run(extra={"DIAGNOSTICS_ROOT": "relative"})
        self.assertIn("DIAGNOSTICS_ROOT", result.out)
        self.assertIn("using the real root", result.out)

    def test_leading_zero_values_are_decimal(self):
        self.sim.write("proc/meminfo", "MemTotal: 2621440 kB\n")
        result = self.sim.run(extra={"DIAGNOSTICS_WARN_RAM_MB": "0002000"})
        self.assertEqual(result.counts(), (0, 0))


class SystemTest(SimTestCase):
    def test_pid1_and_cgroup(self):
        self.sim.write("proc/1/comm", "bash\n")
        self.sim.remove("sys/fs/cgroup/cgroup.controllers")
        result = self.sim.run()
        self.assertIn("bash (systemd expected)", result.out)
        self.assertEqual(result.counts(), (1, 1))

    def test_uptime_and_architecture_are_ok_rows(self):
        result = self.sim.run()
        self.assertTrue(result.line_with("Uptime").lstrip().startswith("✔"))
        self.assertTrue(result.line_with("Architecture").lstrip().startswith("✔"))

    def test_missing_uptime_is_unknown_with_reason(self):
        result = self.sim.run(without=("uptime",))
        self.assertIn("NOT CHECKABLE — uptime failed (", result.line_with("Uptime"))
        self.assertTrue(result.line_with("Uptime").lstrip().startswith("?"))
        self.assertEqual((*result.counts(), result.unknowns()), (0, 0, 1))


class ServicesTest(SimTestCase):
    def run_mongodb_checks_for_version(self, package_version):
        env = self.sim.environ()
        real = Runner(config_mod.load(env), env)
        calls = []

        def handler(argv):
            if argv[0] == "dpkg-query":
                calls.append(argv)
                return ProbeResult("OK", rc=0, stdout=package_version + "\n")
            return real.run(argv)

        ctx = support.make_context(self.sim, support.FakeRunner(handler))
        supporting = support.rows_of(services.build_supporting(ctx))
        listener_rows = support.rows_of(listeners.build(ctx))
        volume_rows = support.rows_of(volumes.build(ctx))
        owner_rows = support.rows_of(ownership.build(ctx))
        return calls, supporting, listener_rows, volume_rows, owner_rows

    def test_mongodb_checks_follow_network_major_version(self):
        calls, supporting, listener_rows, volume_rows, owner_rows = self.run_mongodb_checks_for_version("1:11.0.0-1")
        self.assertEqual(len(calls), 1)
        self.assertNotIn("MongoDB", supporting)
        self.assertNotIn("MongoDB (internal)", listener_rows)
        self.assertNotIn("27117/tcp", listener_rows)
        self.assertNotIn("MongoDB data", volume_rows)
        self.assertNotIn("Unused MongoDB path", volume_rows)
        self.assertNotIn("MongoDB data dir", volume_rows)
        self.assertNotIn("MongoDB data", owner_rows)
        self.assertNotIn("MongoDB log", owner_rows)

        self.sim.set_unit("unifi-mongodb", "active", "enabled")
        calls, supporting, listener_rows, volume_rows, owner_rows = self.run_mongodb_checks_for_version(
            "10.1.89-34117-1"
        )
        self.assertEqual(len(calls), 1)
        self.assertEqual(supporting["MongoDB"].status, Status.OK)
        self.assertEqual(listener_rows["27117/tcp"].status, Status.OK)
        self.assertIn("Unused MongoDB path", volume_rows)
        self.assertIn("MongoDB data dir", volume_rows)
        self.assertIn("MongoDB data", owner_rows)

    def test_unknown_network_version_reports_mongodb_as_unknown(self):
        env = self.sim.environ()
        real = Runner(config_mod.load(env), env)
        calls = []

        def handler(argv):
            if argv[0] == "dpkg-query":
                calls.append(argv)
                return ProbeResult("EXIT", rc=1, reason="exit status 1")
            return real.run(argv)

        ctx = support.make_context(self.sim, support.FakeRunner(handler))
        supporting = support.rows_of(services.build_supporting(ctx))
        listener_rows = support.rows_of(listeners.build(ctx))
        volume_rows = support.rows_of(volumes.build(ctx))
        owner_rows = support.rows_of(ownership.build(ctx))
        self.assertEqual(len(calls), 1)
        for rows, label in (
            (supporting, "MongoDB"),
            (listener_rows, "MongoDB (internal)"),
            (volume_rows, "MongoDB data"),
            (volume_rows, "MongoDB data dir"),
            (owner_rows, "MongoDB data"),
        ):
            self.assertEqual(rows[label].status, Status.UNKNOWN)
            self.assertIn("exit status 1", rows[label].note)

    def test_new_unifi_services_are_optional_checks(self):
        self.sim.set_unit("unifi-innerspace", "active", "enabled")
        rows = support.rows_of(services.build_unifi(support.make_context(self.sim)))
        self.assertEqual(rows["UniFi Innerspace"].status, Status.OK)
        self.assertEqual(rows["UniFi Identity"].status, Status.NA)

    def test_restart_count_threshold(self):
        self.sim.set_unit("unifi", "active", "enabled", 7)
        result = self.sim.run()
        self.assertIn("active but restarted 7x — unstable", result.out)
        self.assertEqual(result.counts(), (0, 1))

    def test_failed_unit_gets_journal_excerpt_and_hint_below_its_row(self):
        self.sim.set_unit("unifi", "failed", "enabled")
        self.sim.journal_lines("journal/unit-unifi", 20, "Jan 01 host unifi[1]: line %d")
        lines = self.sim.run().out.splitlines()
        index = next(i for i, line in enumerate(lines) if "FAILED" in line)
        self.assertIn("Last journal entries:", lines[index + 1])
        self.assertEqual(sum(1 for line in lines if "│ Jan 01 host unifi[1]" in line), 15)

    def test_unit_hint_signatures_in_order(self):
        cases = [
            ("status=6/ABRT", "SIGABRT (status=6)"),
            ("status=11/SEGV", "SIGSEGV (status=11)"),
            ("Out of memory: Killed process 3", "OOM-kill messages"),
            ("EACCES: permission denied", "Possible cause: volume ownership"),
            ("bind() failed", "bind failure"),
            ("ECONNREFUSED", "connection refused"),
            ("x509: bad certificate", "TLS/certificate error"),
        ]
        for text, hint in cases:
            with self.subTest(text=text):
                self.sim.set_unit("nginx", "failed", "enabled")
                self.sim.write("journal/unit-nginx", f"Jan 01 host nginx[1]: {text}\n")
                self.assertIn(hint, self.sim.run().out)

    def test_rabbitmq_erlang_hint_is_specific(self):
        self.sim.set_unit("rabbitmq-server", "failed", "enabled")
        self.sim.write("journal/unit-rabbitmq-server", "Jan 01 host rabbitmq-server[1]: beam.smp crashed\n")
        self.assertIn("RabbitMQ/Erlang crash", self.sim.run().out)

    def test_crash_loop_hint_from_restart_counter(self):
        self.sim.set_unit("unifi", "active", "enabled", 9)
        self.sim.write(
            "journal/unit-unifi",
            "Jan 01 host systemd[1]: unifi.service: Scheduled restart job, restart counter is at 9.\n",
        )
        self.assertIn("Crash loop: service has restarted 9 times.", self.sim.run().out)

    def test_activating_is_a_warning(self):
        self.sim.set_unit("unifi-core", "activating")
        self.assertEqual(self.sim.run().counts(), (0, 1))

    def test_optional_unit_states(self):
        self.sim.set_unit("ulp-go", "inactive", "disabled")
        self.assertEqual(self.sim.run().counts(), (0, 0))
        self.sim.set_unit("ulp-go", "inactive", "enabled")
        result = self.sim.run()
        self.assertIn("inactive but enabled", result.out)
        self.assertEqual(result.counts(), (0, 1))

    def test_unit_state_with_pipe_keeps_its_text(self):
        self.sim.set_unit("nginx", "a|b", "enabled")
        self.assertIn("unknown state: a|b", self.sim.run().out)

    def test_dead_systemctl_gives_one_row_per_section(self):
        self.sim.touch("ctl/fail")
        result = self.sim.run()
        self.assertEqual(result.out.count("unit states not checked"), 2)
        self.assertIn("systemctl cannot reach systemd (exit 1)", result.out)
        self.assertEqual(result.counts()[0], 0)

    def test_one_unprobeable_unit_does_not_hide_the_others(self):
        env = self.sim.environ()
        real = Runner(config_mod.load(env), env)

        def handler(argv):
            if argv[:3] == ["systemctl", "cat", "unifi-core.service"]:
                return ProbeResult(TIMEOUT, reason="timed out after 5s")
            return real.run(argv)

        rows = support.rows_of(services.build_unifi(support.make_context(self.sim, support.FakeRunner(handler))))
        self.assertEqual(rows["UniFi Core"].status, Status.UNKNOWN)
        self.assertEqual(rows["UniFi Network"].status, Status.OK)
        self.assertNotIn("Services", rows)

    def test_hanging_systemctl_is_unknown_and_fast(self):
        self.sim.touch("ctl/hang")
        result = self.sim.run(extra={"DIAGNOSTICS_QUERY_TIMEOUT": "1"})
        self.assertIn("systemctl timed out after 1s", result.out)
        self.assertEqual(result.counts()[0], 0)

    def test_existing_cluster_without_server_binaries_is_fail_in_both_sections(self):
        self.sim.remove("usr/lib/postgresql/14")
        result = self.sim.run()
        self.assertGreaterEqual(result.counts()[0], 2)
        self.assertIn("server binaries missing for existing cluster", result.out)
        self.assertIn("14/apps", result.out)
        self.assertIn("Upgrade manually", result.out)
        self.assertNotIn("ulp-go-syslog", result.out)


class DatabaseTest(SimTestCase):
    def test_uninitialised_cluster(self):
        self.sim.remove("var/lib/postgresql/14/apps/PG_VERSION")
        result = self.sim.run()
        self.assertIn("not initialized", result.out)
        self.assertIn("the upstream initialization did not finish", result.out)
        self.assertNotIn("preseed", result.out.lower())

    def test_pg_not_running_skips_database_checks(self):
        self.sim.set_unit("postgresql@14-apps", "inactive", "enabled")
        result = self.sim.run()
        self.assertIn("PostgreSQL not running — skipped", result.out)
        self.assertEqual(result.counts()[0], 1)

    def test_only_the_first_missing_database_carries_the_hint(self):
        for unit in ("ulp-go", "ucs-agent", "unifi-directory"):
            self.sim.set_unit(unit)
        self.sim.write("pg/databases", "unifi-identity-update\n")
        result = self.sim.run()
        self.assertEqual(result.out.count("the service creates its own databases"), 1)
        self.assertEqual(result.counts()[0], 4)

    def test_database_of_an_uninstalled_component_is_na_not_missing(self):
        self.sim.write("pg/databases", "unifi-identity-update\n")
        result = self.sim.run()
        self.assertIn("absent; ucs-agent is not installed", result.line_with("ucs-agent"))
        self.assertEqual(result.counts()[0], 0)

    def test_hanging_psql_is_unknown_and_stays_short(self):
        self.sim.touch("pg/hang")
        result = self.sim.run(extra={"DIAGNOSTICS_QUERY_TIMEOUT": "1"})
        self.assertIn("timed out after 3s", result.out)
        self.assertFalse(result.has("MISSING"))
        self.assertEqual((*result.counts(), result.unknowns()), (0, 0, 1))


class ListenerTest(SimTestCase):
    def test_undetected_mongo_port_is_an_unknown_row(self):
        self.sim.set_unit("unifi-mongodb", cat="ExecStart=/usr/bin/mongod\n")
        self.sim.remove("data/unifi/data/db")
        result = self.sim.run()
        line = result.line_with("MongoDB (internal)")
        self.assertIn("not detected", line)
        self.assertFalse(line.lstrip().startswith("✔"))

    def test_missing_listener_is_fail_with_hints_below(self):
        self.sim.write("ss.out", "\n".join(support_ss(skip="3478")) + "\n")
        lines = self.sim.run().out.splitlines()
        index = next(i for i, line in enumerate(lines) if "NOT listening — STUN" in line)
        self.assertIn("Check which service owns this port", lines[index + 1])

    def test_port_must_match_exactly(self):
        self.sim.write(
            "ss.out", "\n".join([*support_ss(skip="443"), "tcp LISTEN 0 4096 0.0.0.0:4430 0.0.0.0:*"]) + "\n"
        )
        self.assertIn("NOT listening — Web UI", self.sim.run().out)

    def test_ss_failure_is_unknown(self):
        self.sim.touch("ss.fail")
        result = self.sim.run()
        self.assertIn("NOT CHECKABLE — ss failed (exit status 1)", result.out)
        self.assertEqual((*result.counts(), result.unknowns()), (0, 0, 1))

    def test_hanging_ss_is_unknown(self):
        self.sim.touch("ss.hang")
        result = self.sim.run(extra={"DIAGNOSTICS_QUERY_TIMEOUT": "1"})
        self.assertIn("ss failed (timed out after 1s)", result.out)


def support_ss(skip):
    return [line for line in support.SS if ":" + skip + " " not in line]


class VolumeTest(SimTestCase):
    def test_missing_optional_paths_warn_but_required_data_path_fails(self):
        self.sim.remove("srv")
        result = self.sim.run()
        self.assertTrue(result.line_with("Srv data").lstrip().startswith("⚠"))
        self.assertEqual(result.counts()[0], 0)
        self.sim.remove("data")
        self.assertTrue(self.sim.run().line_with("Application data").lstrip().startswith("✖"))
        self.sim.set_mounts([v for v in support.VOLUMES if v != "var/lib/unifi"])
        self.sim.remove("var/lib/unifi")
        result = self.sim.run()
        self.assertIn("directory absent", result.out)

    def test_not_a_mountpoint_warns(self):
        self.sim.set_mounts([v for v in support.VOLUMES if v != "srv"])
        result = self.sim.run()
        self.assertIn("not bind-mounted", result.out)
        self.assertEqual(result.counts(), (0, 1))

    def test_volume_above_the_data_path_counts_as_persistent(self):
        self.sim.set_mounts([v for v in support.VOLUMES if v != "var/lib/postgresql"] + ["var/lib"])
        self.assertNotIn("not bind-mounted", self.sim.run().out)

    def test_free_space_thresholds(self):
        self.sim.write("df.map", f"{self.sim.fx}/srv 1048576\n{self.sim.fx}/var/log 5242880\n")
        result = self.sim.run()
        self.assertIn("CRITICAL: 1024 MB free", result.out)
        self.assertIn("5120 MB free", result.line_with("Log files"))
        self.assertEqual(result.counts(), (1, 0))

    def test_df_without_a_number_is_unknown_never_zero_free(self):
        self.sim.touch("df.headeronly")
        result = self.sim.run()
        self.assertIn("free space not determinable", result.out)
        self.assertNotRegex(result.out, r"(?<![0-9])0 MB free")
        self.assertEqual(result.counts()[0], 0)


class VolumeDatabasePathTest(SimTestCase):
    def test_absent_mongo_path_is_na_when_another_dir_is_used(self):
        self.sim.remove("var/lib/mongodb")
        result = self.sim.run()
        self.assertIn("/var/lib/mongodb is not used by the running servers", result.out)
        self.assertEqual(result.counts()[0], 0)

    def test_absent_mongo_path_fails_when_dir_undetected(self):
        self.sim.remove("var/lib/mongodb")
        self.sim.remove("units/unifi-mongodb.cat")
        self.sim.remove("data/unifi/data/db")
        self.assertTrue(self.sim.run().line_with("path does not exist").lstrip().startswith("✖"))

    def test_absent_mongo_path_in_use_is_fail(self):
        self.sim.set_unit(
            "unifi-mongodb", cat="[Service]\nExecStart=/usr/bin/mongod --port 27117 --dbpath /var/lib/mongodb\n"
        )
        self.sim.remove("var/lib/mongodb")
        self.assertTrue(self.sim.run().line_with("path does not exist").lstrip().startswith("✖"))

    def test_data_dir_below_the_mongo_path_is_in_use(self):
        self.sim.set_unit(
            "unifi-mongodb", cat="[Service]\nExecStart=/usr/bin/mongod --port 27117 --dbpath /var/lib/mongodb/db\n"
        )
        self.sim.write("var/lib/mongodb/db/WiredTiger", "x")
        result = self.sim.run()
        self.assertNotIn("Unused MongoDB path", result.out)
        self.assertTrue(result.line_with("MongoDB data dir").lstrip().startswith("✔"))


class ConfigurationTest(SimTestCase):
    def test_empty_version_and_platform_are_failures(self):
        for path, label in (("usr/lib/version", "Version file"), ("usr/lib/platform", "Platform")):
            with self.subTest(path=path):
                previous = Path(self.sim.fx, path).read_text()
                self.sim.write(path, " \n")
                row = self.sim.run().line_with(label)
                self.assertIn("missing or empty", row)
                self.assertTrue(row.lstrip().startswith("✖"))
                self.sim.write(path, previous)

    def test_uuid_rules(self):
        self.sim.write("data/uos_uuid", "not-a-uuid\n")
        self.assertIn("invalid format: not-a-uuid", self.sim.run().out)
        self.sim.remove("data/uos_uuid")
        self.assertIn("Generated on first boot", self.sim.run().out)

    def test_uuid_valid_line_in_invalid_content_fails(self):
        self.sim.write("data/uos_uuid", "garbage\n12345678-1234-5234-8234-123456789abc\n")
        self.assertEqual(self.sim.run().counts()[0], 1)

    def test_system_ip_rejects_malformed_hosts(self):
        for value in (":", "..", "a..b", "-a.example", "a-.example", "host.", "1.2.3.999", "a" * 64, "a b"):
            with self.subTest(value=value):
                self.sim.write("data/unifi/data/system.properties", f"system_ip={value}\n")
                self.assertIn("invalid value in system.properties", self.sim.run().out)
        for value in ("10.0.0.5", "fe80::1", "unifi.example.com", "nas-1"):
            with self.subTest(value=value):
                self.sim.write("data/unifi/data/system.properties", f"system_ip={value}\n")
                self.assertNotIn("invalid value in system.properties", self.sim.run().out)

    def test_console_model_outcomes(self):
        self.sim.write("sbin/ubnt-tools", "#!/bin/sh\nexit 0\n", 0o755)
        result = self.sim.run()
        self.assertIn("unresolved — unifi-core cannot start", result.out)
        self.assertEqual(result.counts()[0], 1)
        self.sim.write("sbin/ubnt-tools", "#!/bin/sh\nexit 3\n", 0o755)
        result = self.sim.run()
        self.assertIn("NOT CHECKABLE — ubnt-tools id failed (exit status 3)", result.out)
        self.assertEqual((*result.counts(), result.unknowns()), (0, 0, 1))

    def test_absent_ubnt_tools_is_unknown_not_ok(self):
        self.sim.remove("sbin/ubnt-tools")
        result = self.sim.run()
        self.assertIn("NOT CHECKABLE — ubnt-tools not present — skipped", result.out)
        self.assertEqual((*result.counts(), result.unknowns()), (0, 0, 1))

    def test_system_ip_rules(self):
        cases = [
            ("foo=bar\n", "not set in system.properties"),
            ("system_ip=\n", "not set in system.properties"),
            ("system_ip=bad value!\n", "invalid value in system.properties"),
            ("system_ip=1.1.1.1\nsystem_ip=2.2.2.2\n", "2.2.2.2 (key defined multiple times, last value used)"),
        ]
        for text, expected in cases:
            with self.subTest(text=text):
                self.sim.write("data/unifi/data/system.properties", text)
                self.assertIn(expected, self.sim.run().out)
        self.sim.remove("data/unifi/data/system.properties")
        self.assertIn("system.properties missing", self.sim.run().out)

    def test_system_ip_uses_network_data_not_legacy_file(self):
        self.sim.write("var/lib/unifi/system.properties", "system_ip=192.0.2.1\n")
        self.sim.write("data/unifi/data/system.properties", "# system_ip=a.b.c.d\n")
        self.assertIn("not set in system.properties", self.sim.run().out)
        self.sim.write("data/unifi/data/system.properties", "system_ip=unifi.example.com\n")
        self.assertIn("unifi.example.com", self.sim.run().out)

    def test_network_restore_cache_reports_action_and_package_without_claiming_health(self):
        self.sim.write("etc/os-release", "VERSION_CODENAME=trixie\n")
        self.sim.write("persistent/dpkg/trixie/actions/unifi", "unpack\n")
        self.sim.write("persistent/dpkg/trixie/packages/unifi_11.1.61-38169-1_all.deb", "fixture")
        result = self.sim.run()
        self.assertIn("action=unpack; unifi_11.1.61-38169-1_all.deb", result.out)

    def test_network_restore_cache_handles_missing_or_invalid_data(self):
        self.sim.write("etc/os-release", "VERSION_CODENAME=trixie\n")
        self.sim.write("persistent/dpkg/trixie/actions/unifi", "unexpected\n")
        result = self.sim.run()
        self.assertIn("action unknown; packages unavailable", result.out)
        self.sim.remove("etc/os-release")
        self.assertIn("OS codename unknown", self.sim.run().out)

    def test_network_package_status_and_probe_failure(self):
        self.assertIn("ii  11.1.61-38169-1", self.sim.run({"DIAG_UNIFI_VERSION": "11.1.61-38169-1"}).out)
        self.assertIn("unavailable", self.sim.run({"DIAG_DPKG_QUERY_FAIL": "1"}).line_with("Network package"))

    def test_network_package_not_fully_installed_fails(self):
        for state in ("iHR", "iU ", "un "):
            with self.subTest(state=state):
                result = self.sim.run({"DIAG_UNIFI_STATE": state, "DIAG_UNIFI_VERSION": "10.6.109-36013-1"})
                self.assertIn("is not fully installed", result.line_with("Network package"))
                self.assertEqual(result.rc, 1)

    def test_updated_network_package_missing_from_cache_warns(self):
        version = "11.1.61-38169-1"
        self.sim.write("etc/os-release", "VERSION_CODENAME=trixie\n")
        self.sim.write("persistent/dpkg/trixie/packages/unifi_10.6.109-36013-1_all.deb", "fixture")
        self.sim.write("var/log/dpkg.log", f"2026-01-01 10:00:00 upgrade unifi:all 10.6.109-36013-1 {version}\n")
        result = self.sim.run({"DIAG_UNIFI_VERSION": version})
        self.assertIn(f"installed version {version} is not cached", result.line_with("Network restore cache"))
        self.sim.write("persistent/dpkg/trixie/packages/unifi_11.1.61-38169-1_all.deb", "fixture")
        result = self.sim.run({"DIAG_UNIFI_VERSION": version})
        self.assertNotIn("is not cached", result.out)

    def test_network_cache_without_upgrade_evidence_is_not_flagged(self):
        self.sim.write("etc/os-release", "VERSION_CODENAME=trixie\n")
        self.sim.write("persistent/dpkg/trixie/actions/unifi", "unpack\n")
        self.assertNotIn("is not cached", self.sim.run({"DIAG_UNIFI_VERSION": "11.1.61-38169-1"}).out)


class FunctionalHealthTest(SimTestCase):
    def test_missing_healthcheck_is_unknown_not_ok(self):
        self.sim.remove("hc/healthcheck")
        result = self.sim.run()
        self.assertIn("NOT CHECKABLE — healthcheck not executable", result.line_with("Readiness"))
        self.assertEqual((result.rc, result.unknowns()), (1, 1))

    def test_check_lines_become_rows_and_fail_counts(self):
        self.sim.write("hc/healthcheck", '#!/bin/sh\ncat "$DIAG_FX/hc/out"\nexit 1\n', 0o755)
        self.sim.write(
            "hc/out", "CHECK web-ui FAIL https 502\nCHECK mongodb UNKNOWN no answer\nCHECK x WEIRD y\nRESULT FAIL\n"
        )
        result = self.sim.run()
        self.assertTrue(result.line_with("web-ui").lstrip().startswith("✖"))
        self.assertTrue(result.line_with("mongodb").lstrip().startswith("?"))
        self.assertIn("unrecognised state 'WEIRD'", result.out)
        self.assertEqual((result.counts()[0], result.unknowns()), (1, 2))

    def test_systemd_still_starting_is_a_warning_not_a_failure(self):
        result = self._health("CHECK systemd FAIL still starting (state: starting)\nRESULT FAIL\n", 1)
        self.assertFalse(result.line_with("systemd").lstrip().startswith("✖"))
        self.assertIn("still starting", result.line_with("systemd"))

    def test_exit_one_without_failed_check_is_a_failure(self):
        self.sim.write("hc/healthcheck", "#!/bin/sh\necho 'CHECK a OK fine'\nexit 1\n", 0o755)
        self.assertIn("without naming a failed check", self.sim.run().out)

    def _health(self, out, rc):
        self.sim.write("hc/healthcheck", f'#!/bin/sh\ncat "$DIAG_FX/hc/out"\nexit {rc}\n', 0o755)
        self.sim.write("hc/out", out)
        return self.sim.run()

    def test_exit_two_with_only_ok_lines_is_not_green(self):
        result = self._health("CHECK a OK fine\nRESULT UNKNOWN\n", 2)
        self.assertIn("no check reported UNKNOWN", result.line_with("Readiness"))
        self.assertEqual(result.unknowns(), 1)

    def test_exit_one_without_check_lines_is_a_failure(self):
        result = self._health("", 1)
        self.assertTrue(result.line_with("Readiness").lstrip().startswith("✖"))
        self.assertEqual(result.counts()[0], 1)

    def test_exit_zero_with_contradicting_output_is_unknown(self):
        cases = [
            ("CHECK a FAIL x\nRESULT PASS\n", "not OK"),
            ("CHECK a UNKNOWN x\nRESULT PASS\n", "not OK"),
            ("CHECK a OK x\n", "no RESULT line"),
            ("CHECK a OK x\nRESULT FAIL\n", "contradicts exit 0"),
        ]
        for out, reason in cases:
            with self.subTest(out=out):
                result = self._health(out, 0)
                self.assertIn(reason, result.line_with("Readiness"))
                self.assertGreaterEqual(result.unknowns(), 1)

    def test_more_than_max_rows_adds_a_truncation_row(self):
        out = "".join(f"CHECK c{i} OK fine\n" for i in range(53)) + "RESULT PASS\n"
        result = self._health(out, 0)
        self.assertIn("output truncated, 3 more CHECK lines", result.out)
        self.assertEqual(result.unknowns(), 1)

    def test_hidden_failed_check_still_counts_for_exit_one(self):
        out = "".join(f"CHECK c{i} OK fine\n" for i in range(50)) + "CHECK late FAIL x\nRESULT FAIL\n"
        self.assertNotIn("without naming a failed check", self._health(out, 1).out)

    def test_hard_error_exit_is_unknown(self):
        self.sim.write("hc/healthcheck", "#!/bin/sh\nexit 3\n", 0o755)
        self.assertIn("healthcheck exited with status 3", self.sim.run().out)


class StartLimitTest(SimTestCase):
    """Units in start-limit-hit are reported with a manual recovery hint and are never restarted."""

    def limit(self, unit="ulp-go", result="start-limit-hit"):
        self.sim.write(f"units/{unit}", f"state=failed\nenabled=enabled\nrestarts=0\nresult={result}\n")

    def test_start_limit_hit_fails_with_a_manual_reset_hint(self):
        self.limit()
        out = self.sim.run().out
        self.assertIn("start-limit-hit (ActiveState=failed)", out)
        manual = "Next (manual, after the cause is fixed): systemctl reset-failed ulp-go.service, then"
        self.assertIn(manual + " systemctl start ulp-go.service.", out)

    def test_the_diagnostics_never_reset_or_start_a_unit(self):
        self.limit()
        self.sim.run()
        self.assertFalse(Path(self.sim.fx, "ctl", "mutations").exists())

    def test_a_failed_unit_with_another_result_is_not_a_start_limit(self):
        self.limit(result="exit-code")
        out = self.sim.run().out
        self.assertNotIn("start-limit-hit (ActiveState", out)
        self.assertIn("none of 1 failed unit(s) is in start-limit-hit", out)

    def test_more_failed_units_than_the_limit_are_reported_as_unchecked(self):
        for number in range(startlimit.MAX_UNITS + 1):
            self.limit(unit=f"unit-{number}", result="exit-code")
        out = self.sim.run().out
        self.assertIn(f"only the first {startlimit.MAX_UNITS} of {startlimit.MAX_UNITS + 1}", out)
        self.assertNotIn("none of", out)

    def test_no_failed_unit_is_ok(self):
        self.assertIn("no failed unit", self.sim.run().out)

    def test_unreachable_systemd_is_unknown_not_ok(self):
        self.sim.touch("ctl/fail")
        section = startlimit.build(support.make_context(self.sim))
        self.assertEqual(section.rows[0].status, Status.UNKNOWN)


class JournalTest(SimTestCase):
    def test_window_comes_from_one_constant(self):

        out = self.sim.run().out
        self.assertIn(f"last {JOURNAL_WINDOW_MIN} minutes", out)
        self.assertIn(f"last {JOURNAL_WINDOW_MIN} min,", out)
        self.assertIn(f"'{JOURNAL_WINDOW_MIN} min ago'", FULL_VIEW)

    def test_clean_journal(self):
        self.assertIn("No error-level journal entries", self.sim.run().out)

    def test_noise_is_filtered(self):
        self.sim.write("journal/global", "-- Logs begin at x\nJan 01 h smartd[1]: noisy\n")
        self.assertEqual(self.sim.run().counts(), (0, 0))

    def test_entries_are_listed_with_hints(self):
        self.sim.write(
            "journal/global",
            "Jan 01 h a[1]: Out of memory: Killed process 1\nJan 01 h b[1]: status=11/SEGV\n"
            "Jan 01 h c[1]: Permission denied\nJan 01 h d[1]: bind() failed\n"
            "Jan 01 h e[1]: connection refused\nJan 01 h f[1]: status=6/ABRT\n"
            "Jan 01 h systemd[1]: x.service: Scheduled restart job, restart counter is at 12.\n",
        )
        result = self.sim.run()
        self.assertIn("7 error-level entries, matching a known problem class:", result.out)
        for text in (
            "OOM kill detected",
            "SIGSEGV detected",
            "SIGABRT detected",
            "Permission denied — possible",
            "Port conflict inside container",
            "Connection refused — possible",
            "Crash loop: x.service has restarted 12x",
        ):
            self.assertIn(text, result.out)
        self.assertEqual(result.counts(), (0, 1))

    def test_tmpfs_mount_warning_is_information_with_hints_not_a_warning(self):
        self.sim.write("journal/global", "Jan 01 h unifi[1417]: Warning: Could not mount tmpfs to /var/opt/unifi/tmp\n")
        result = self.sim.run()
        self.assertIn("a known non-fatal condition among them (informational):", result.out)
        self.assertIn("Possible cause: the container lacks the privilege to mount filesystems", result.out)
        self.assertEqual(result.counts(), (0, 0))

    def test_tmpfs_warning_next_to_a_problem_class_keeps_the_warning(self):
        self.sim.write(
            "journal/global", "Jan 01 h unifi[1]: Could not mount tmpfs to /x\nJan 01 h a[1]: status=11/SEGV\n"
        )
        self.assertEqual(self.sim.run().counts(), (0, 1))

    NETWORKD = (
        "Jan 01 h networkd-dispatcher[88]: ERROR:Unknown state for interface NetworkctlListState("
        "idx=2, name='eth0', type='ether', operational='-', administrative='unmanaged'): UnknownState: -\n"
    )

    def test_exact_networkd_dispatcher_signature_is_known_non_blocking_information(self):
        self.sim.write("journal/global", self.NETWORKD + "Jan 01 h networkd-dispatcher[88]: UnknownState: -\n")
        result = self.sim.run()
        self.assertIn("a known non-fatal condition among them (informational):", result.out)
        self.assertIn("networkd-dispatcher reports an interface with operational state '-'", result.out)
        self.assertEqual(result.counts(), (0, 0))

    def test_a_different_networkd_dispatcher_error_is_not_classified(self):
        self.sim.write(
            "journal/global",
            "Jan 01 h networkd-dispatcher[88]: ERROR:Unknown state for interface NetworkctlListState("
            "idx=2, name='eth0', operational='carrier', administrative='configured')\n"
            "Jan 01 h networkd-dispatcher[88]: Traceback (most recent call last):\n",
        )
        result = self.sim.run()
        self.assertIn("none matching a known problem class (informational):", result.out)
        self.assertNotIn("networkd-dispatcher reports an interface", result.out)
        self.assertIn("operational='carrier'", result.out)
        self.assertIn("Traceback (most recent call last):", result.out)

    def test_a_generic_traceback_stays_visible_and_unclassified(self):
        self.sim.write(
            "journal/global",
            "Jan 01 h python3[9]: Traceback (most recent call last):\n"
            "Jan 01 h python3[9]: UnknownState: -\n"
            "Jan 01 h other[1]: operational='-' unmanaged\n",
        )
        result = self.sim.run()
        self.assertNotIn("networkd-dispatcher reports an interface", result.out)
        self.assertNotIn("a known non-fatal condition", result.out)
        self.assertIn("python3[9]: Traceback (most recent call last):", result.out)
        self.assertIn("python3[9]: UnknownState: -", result.out)

    def test_other_errors_next_to_the_networkd_signature_stay_listed_and_classified(self):
        self.sim.write("journal/global", self.NETWORKD + "Jan 01 h a[1]: status=11/SEGV\nJan 01 h b[2]: Traceback\n")
        result = self.sim.run()
        self.assertEqual(result.counts(), (0, 1))
        self.assertIn("a[1]: status=11/SEGV", result.out)
        self.assertIn("b[2]: Traceback", result.out)

    def test_more_than_fifty_lines_are_truncated_with_total(self):
        self.sim.journal_lines("journal/global", 60, "Jan 01 h svc[1]: error %d")
        result = self.sim.run()
        self.assertIn("… 60 total. Full view:", result.out)
        self.assertEqual(result.out.count("│ Jan 01 h svc[1]: error"), 50)

    def test_capped_read_does_not_claim_a_total(self):
        self.sim.journal_lines("journal/global", 12, "Jan 01 h svc[1]: error %d")
        result = self.sim.run(extra={"DIAGNOSTICS_JOURNAL_MAX_LINES": "10"})
        self.assertIn(
            "at least 10 error-level entries, none matching a known problem class (informational):", result.out
        )
        self.assertIn("journal read capped at 10 lines", result.out)

    def test_journal_failure_is_unknown_with_reason(self):
        self.sim.touch("journal/global-fail")
        result = self.sim.run()
        self.assertIn(
            "Journal unavailable — error status unknown (Failed to open journal: Permission denied)", result.out
        )
        self.assertEqual((*result.counts(), result.unknowns()), (0, 0, 1))

    def test_hanging_journal_is_unknown(self):
        self.sim.touch("journal/hang")
        result = self.sim.run(extra={"DIAGNOSTICS_QUERY_TIMEOUT": "1"})
        self.assertIn("NOT CHECKABLE: journalctl timed out after 3s", result.out)

    def test_journald_down_warns(self):
        self.sim.set_unit("systemd-journald", "inactive", "enabled")
        self.assertIn("journald not running — cannot read error log", self.sim.run().out)

    def test_control_characters_in_logs_are_removed(self):
        self.sim.write("journal/global", "Jan 01 h svc[1]: \x1b[31mred\x07\n")
        out = self.sim.run().out
        self.assertIn("red", out)
        self.assertNotIn("\x1b", out)


if __name__ == "__main__":
    unittest.main()
