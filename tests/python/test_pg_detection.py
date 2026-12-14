#!/usr/bin/env python3
#
# tests/python/test_pg_detection.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""PostgreSQL instance detection: every select_pg_major case of the regression suite plus cluster names."""

import unittest
from pathlib import Path

from support import FakeRunner, SimRoot, SimTestCase, make_context, rows_of
from uos_diagnostics.checks import pgmap, postgresql
from uos_diagnostics.detect import NO_CLUSTER, NO_SERVER, pg_connection, select_pg
from uos_diagnostics.model import CheckResult, Status
from uos_diagnostics.probe import OK, ProbeResult
from uos_diagnostics.rootfs import RootFS
from uos_diagnostics.running import find_pg_instances


class SelectionTest(SimTestCase):
    def select(self, active=()):
        return select_pg(RootFS(self.sim.fx), lambda unit: unit in active)

    def test_existing_newer_major_wins_with_two_installed(self):
        self.sim.add_pg_bin("16")
        sel, _ = self.select()
        self.assertEqual((sel.major, sel.cluster, sel.unit), ("14", "apps", "postgresql@14-apps"))

    def test_existing_cluster_without_binaries_asks_for_manual_upgrade(self):
        self.sim.remove("usr/lib/postgresql/14")
        self.sim.add_pg_bin("16")
        sel, reason = self.select()
        self.assertIsNone(sel)
        self.assertTrue(reason.startswith(NO_SERVER))

    def _fresh(self):
        self.sim.remove("var/lib/postgresql/14")
        self.sim.remove("etc/default/postgresql")

    def test_fresh_volume_uses_the_auto_start_cluster(self):
        self._fresh()
        self.sim.add_pg_bin("16")
        self.sim.touch("etc/postgresql/14/main/postgresql.conf")
        self.sim.touch("etc/postgresql/16/main/postgresql.conf")
        self.sim.write("etc/postgresql/14/main/start.conf", "# comment\n\ndisabled\n")
        sel, _ = self.select()
        self.assertEqual((sel.major, sel.cluster), ("16", "main"))

    def test_fresh_volume_without_configuration_is_not_determinable(self):
        self._fresh()
        self.sim.add_pg_bin("16")
        sel, reason = self.select()
        self.assertIsNone(sel)
        self.assertIn("Cannot choose a PostgreSQL major", reason)

    def test_fresh_volume_uses_the_unifi_cluster_default(self):
        self._fresh()
        self.sim.touch("etc/default/postgresql/14-apps")
        sel, _ = self.select()
        self.assertEqual((sel.major, sel.cluster), ("14", "apps"))

    def test_other_major_is_followed(self):
        self.sim.remove("usr/lib/postgresql/14")
        self.sim.remove("var/lib/postgresql/14")
        self.sim.add_pg_bin("17")
        self.sim.set_pg_cluster("17", "main")
        self.assertEqual(self.select()[0].unit, "postgresql@17-main")

    def test_single_installed_major_without_any_cluster_is_missing(self):
        self._fresh()
        sel, reason = self.select()
        self.assertIsNone(sel)
        self.assertTrue(reason.startswith(NO_CLUSTER))
        self.assertNotIn("main", reason)

    def test_several_cluster_dirs_without_choice_is_undetermined(self):
        self._fresh()
        self.sim.write("var/lib/postgresql/14/a/x", "")
        self.sim.write("var/lib/postgresql/14/b/x", "")
        sel, reason = self.select()
        self.assertIsNone(sel)
        self.assertFalse(reason.startswith(NO_CLUSTER))

    def test_pg_version_mismatch_is_reported(self):
        self.sim.write("var/lib/postgresql/14/apps/PG_VERSION", "16\n")
        sel, reason = self.select()
        self.assertIsNone(sel)
        self.assertIn("does not match its directory major 14", reason)

    def test_active_unit_decides_between_two_clusters(self):
        self.sim.set_pg_cluster("14", "main")
        sel, _ = self.select(active=("postgresql@14-main",))
        self.assertEqual(sel.cluster, "main")
        sel, _ = self.select(active=("postgresql@14-apps",))
        self.assertEqual(sel.cluster, "apps")


class ClusterNameTest(unittest.TestCase):
    def test_6x_cluster_named_apps(self):
        sim = SimRoot()
        self.addCleanup(sim.cleanup)
        sel, _ = select_pg(RootFS(sim.fx), lambda _unit: False)
        self.assertEqual((sel.unit, sel.data_dir), ("postgresql@14-apps", "/var/lib/postgresql/14/apps"))

    def test_main_and_apps_side_by_side_use_the_active_unit(self):
        sim = SimRoot()
        self.addCleanup(sim.cleanup)
        sim.set_pg_cluster("14", "main")
        sel, _ = select_pg(RootFS(sim.fx), lambda unit: unit == "postgresql@14-apps")
        self.assertEqual(sel.cluster, "apps")
        sel, reason = select_pg(RootFS(sim.fx), lambda _unit: False)
        self.assertIsNone(sel)
        self.assertIn("Several PostgreSQL clusters", reason)
        sel, _ = select_pg(RootFS(sim.fx), lambda _unit: True)
        self.assertIsNone(sel)


class ConnectionTest(unittest.TestCase):
    def setUp(self):
        self.sim = SimRoot()
        self.addCleanup(self.sim.cleanup)
        self.sel = select_pg(RootFS(self.sim.fx), lambda _unit: False)[0]

    def test_postmaster_pid_gives_port_and_socket(self):
        self.sim.write("var/lib/postgresql/14/apps/postmaster.pid", "1\n/d\n1\n5433\n/run/pg\n")
        conn = pg_connection(RootFS(self.sim.fx), self.sel)
        self.assertEqual((conn.port, conn.socket_dir, conn.source), (5433, "/run/pg", "postmaster.pid"))
        self.assertEqual(conn.psql_args(), ["-h", "/run/pg", "-p", "5433"])

    def test_config_file_is_the_fallback(self):
        self.sim.remove("var/lib/postgresql/14/apps/postmaster.pid")
        self.sim.write("etc/postgresql/14/apps/postgresql.conf", "port = 5434\nunix_socket_directories = '/run/pg'\n")
        conn = pg_connection(RootFS(self.sim.fx), self.sel)
        self.assertEqual((conn.port, conn.socket_dir, conn.source), (5434, "/run/pg", "postgresql.conf"))

    def test_nothing_recorded_means_default_connection(self):
        self.sim.remove("var/lib/postgresql/14/apps/postmaster.pid")
        self.assertIsNone(pg_connection(RootFS(self.sim.fx), self.sel))

    def test_psql_targets_the_detected_instance(self):
        calls = []

        def handler(argv):
            calls.append(argv)
            if argv[0] == "systemctl":
                return ProbeResult(OK, 0, "active")
            return ProbeResult(
                OK,
                0,
                "D:/var/lib/postgresql/14/apps\nN:ulp-go\nN:ulp-go-syslog\nN:uid\n"
                "N:ucs-agent\nN:unifi-directory\nN:unifi-identity-update",
            )

        ctx = make_context(self.sim, FakeRunner(handler))
        section = postgresql.build(ctx)
        psql = next(c for c in calls if c[0] == "runuser")
        self.assertEqual(psql[:3], ["runuser", "-u", "postgres"])
        self.assertEqual(psql[4], self.sim.fx + "/usr/lib/postgresql/14/bin/psql")
        self.assertEqual(psql[5:9], ["-h", "/var/run/postgresql", "-p", "5432"])
        self.assertIn("postgresql@14-apps", section.rows[0].value)
        self.assertTrue(all(r.status in (Status.OK, Status.NA) for r in section.rows[1:]))

    def _db_rows(self):
        section = postgresql.build(make_context(self.sim))
        return [r for r in section.rows if isinstance(r, CheckResult)]

    def test_matching_data_directory_runs_the_normal_checks(self):
        rows = self._db_rows()
        self.assertTrue(rows and all(r.status is Status.OK for r in rows))

    def test_mismatching_data_directory_is_unknown_and_never_ok_or_fail(self):
        self.sim.write("pg/datadir", "/var/lib/postgresql/16/main\n")
        rows = self._db_rows()
        self.assertEqual([r.status for r in rows], [Status.UNKNOWN])
        self.assertIn("/var/lib/postgresql/16/main", rows[0].note)

    def test_mismatching_instance_with_missing_databases_is_still_unknown(self):
        self.sim.write("pg/datadir", "/var/lib/postgresql/16/main\n")
        self.sim.write("pg/databases", "postgres\n")
        self.assertEqual([r.status for r in self._db_rows()], [Status.UNKNOWN])

    def test_no_connection_data_is_unknown_and_psql_is_not_run(self):
        self.sim.remove("var/lib/postgresql/14/apps/postmaster.pid")
        calls = []

        def handler(argv):
            calls.append(argv)
            return ProbeResult(OK, 0, "active")

        section = postgresql.build(make_context(self.sim, FakeRunner(handler)))
        rows = [r for r in section.rows if isinstance(r, CheckResult)]
        self.assertEqual([r.status for r in rows], [Status.UNKNOWN])
        self.assertFalse([c for c in calls if c[0] == "runuser"])

    def test_undetermined_instance_makes_database_checks_unknown(self):
        self.sim.set_pg_cluster("14", "main")
        ctx = make_context(self.sim, FakeRunner(lambda _argv: ProbeResult(OK, 0, "active")))
        # both clusters exist and both units report active: not determinable
        section = postgresql.build(ctx)
        self.assertEqual(section.rows[1].status, Status.UNKNOWN)

    def test_missing_cluster_is_fail_without_naming_one(self):
        self.sim.remove("var/lib/postgresql/14")
        ctx = make_context(self.sim, FakeRunner(lambda _argv: ProbeResult(OK, 0, "active")))
        section = postgresql.build(ctx)
        self.assertEqual(section.rows[1].status, Status.FAIL)
        self.assertNotIn("main", section.rows[1].note)


class MultiClusterTest(SimTestCase):
    """docker-build 124 on 6.0.24: postgresql@14-apps (5434) and postgresql@14-main (5432) under /data."""

    def setUp(self):
        super().setUp()
        self.sim.set_6024_layout()

    def instances(self):
        return {i.name: i for i in find_pg_instances(RootFS(self.sim.fx))}

    def section(self):
        return postgresql.build(make_context(self.sim))

    def test_both_running_clusters_are_detected_from_locks_and_processes(self):
        found = self.instances()
        self.assertEqual(sorted(found), ["14-apps", "14-main"])
        apps = found["14-apps"]
        self.assertEqual(
            (apps.major, apps.cluster, apps.port, apps.socket_dir, apps.data_dir, apps.pid),
            ("14", "apps", 5434, "/var/run/postgresql", "/data/postgresql/14/apps/data", 609),
        )
        self.assertEqual(apps.source, "lock file + process args")

    def test_lock_file_alone_is_enough(self):
        for pid in (609, 597):
            self.sim.remove(f"proc/{pid}/cmdline")
            self.sim.write(f"proc/{pid}/comm", "postgres\n")
        found = self.instances()
        self.assertEqual(found["14-main"].port, 5432)
        self.assertEqual(found["14-main"].source, "lock file")

    def test_process_arguments_alone_are_enough(self):
        self.sim.remove("run/postgresql")
        self.sim.remove("var/run/postgresql")
        self.sim.add_process(
            609,
            "/usr/lib/postgresql/14/bin/postgres",
            "-D",
            "/data/postgresql/14/apps/data",
            "-c",
            "config_file=/etc/postgresql/14/apps/postgresql.conf",
            "-p",
            "5434",
        )
        found = self.instances()["14-apps"]
        self.assertEqual((found.port, found.source), (5434, "process args"))
        self.assertEqual(found.socket_dir, "/var/run/postgresql")

    def test_stale_lock_of_a_dead_server_is_ignored(self):
        self.sim.remove("proc/609")
        self.assertEqual(sorted(self.instances()), ["14-main"])

    def lock_rows(self):
        return [r for r in self.section().rows if r.label == "PostgreSQL lock"]

    def test_lock_of_a_reused_pid_is_not_a_running_cluster(self):
        self.sim.add_process(609, "/usr/bin/sleep", "600")
        found = self.instances()
        self.assertEqual(sorted(found), ["14-main"])
        rows = self.lock_rows()
        self.assertEqual([r.status for r in rows], [Status.UNKNOWN])
        self.assertIn("pid 609", rows[0].note)
        self.assertIn("not postgres", rows[0].note)

    def test_lock_whose_pid_serves_another_data_directory_is_contradictory(self):
        self.sim.add_process(609, "/usr/lib/postgresql/14/bin/postgres", "-D", "/data/other/data")
        found = self.instances()
        self.assertNotIn("14-apps", found)
        self.assertEqual(found["/data/other/data"].source, "process args")
        self.assertIn("serves /data/other/data", self.lock_rows()[0].note)

    def test_lock_with_an_unidentifiable_pid_is_not_used(self):
        self.sim.remove("proc/609/cmdline")
        self.assertEqual(sorted(self.instances()), ["14-main"])
        self.assertIn("not identifiable", self.lock_rows()[0].note)

    def test_stale_lock_is_ignored_without_a_finding(self):
        self.sim.remove("proc/609")
        self.assertEqual(self.lock_rows(), [])

    def test_unreadable_process_arguments_leave_the_lock_data(self):
        self.sim.add_process(609, "/usr/lib/postgresql/14/bin/postgres")
        apps = self.instances()["14-apps"]
        self.assertEqual((apps.port, apps.data_dir), (5434, "/data/postgresql/14/apps/data"))

    def test_cluster_name_from_etc_when_the_layout_gives_none(self):
        self.sim.write("etc/postgresql/14/web/postgresql.conf", "data_directory = '/data/pg-x'\n")
        self.sim.write("data/pg-x/PG_VERSION", "14\n")
        self.sim.write("run/postgresql/.s.PGSQL.5440.lock", "700\n/data/pg-x\n1\n5440\n/run/postgresql\n")
        self.sim.add_process(700, "/usr/lib/postgresql/14/bin/postgres", "-D", "/data/pg-x")
        self.assertEqual(self.instances()["14-web"].port, 5440)

    def test_each_cluster_is_checked_separately_and_none_is_picked(self):
        rows = rows_of(self.section())
        self.assertEqual(rows["Connection 14-apps"].status, Status.OK)
        self.assertEqual(rows["Connection 14-main"].status, Status.OK)
        self.assertIn("ulp-go", rows["Databases 14-apps"].value)
        self.assertIn("unifi-directory", rows["Databases 14-main"].value)
        self.assertNotIn("Instance", rows)

    def test_psql_targets_each_cluster_by_socket_and_port(self):
        calls = []

        def handler(argv):
            calls.append(argv)
            return ProbeResult(OK, 0, "")

        postgresql.build(make_context(self.sim, FakeRunner(handler)))
        psql = [c for c in calls if c[0] == "runuser"]
        self.assertEqual(
            sorted(tuple(c[5:9]) for c in psql),
            [("-h", "/var/run/postgresql", "-p", "5432"), ("-h", "/var/run/postgresql", "-p", "5434")],
        )
        self.assertTrue(all("-X" in c for c in psql))

    def test_expected_databases_are_unknown_when_the_cluster_mapping_is_not_proven(self):
        rows = rows_of(self.section())
        row = rows["Component databases"]
        self.assertNotIsInstance(row, CheckResult)
        self.assertIn("not proven", row.value)
        judged = [r.status for r in self.section().rows if isinstance(r, CheckResult) and r.status is not Status.OK]
        self.assertEqual(judged, [])
        for name in ("ulp-go", "ucs-agent"):
            self.assertNotIn(name, rows)

    def test_a_mismatching_data_directory_is_unknown_for_that_cluster_only(self):
        self.sim.write("pg/datadir.5434", "/somewhere/else\n")
        rows = rows_of(self.section())
        self.assertEqual(rows["Connection 14-apps"].status, Status.UNKNOWN)
        self.assertEqual(rows["Connection 14-main"].status, Status.OK)

    def test_binaries_of_a_major_without_a_cluster_are_no_finding(self):
        result = self.sim.run()
        self.assertNotIn("installed 14 16", result.out)
        self.assertEqual(result.counts(), (0, 0))

    def test_a_single_running_cluster_proves_the_mapping(self):
        for rel in ("proc/597", "run/postgresql/.s.PGSQL.5432.lock", "var/run/postgresql/.s.PGSQL.5432.lock"):
            self.sim.remove(rel)
        self.sim.set_unit("unifi-directory")
        rows = rows_of(self.section())
        self.assertEqual(rows["ulp-go"].status, Status.OK)
        self.assertEqual(rows["unifi-directory"].status, Status.FAIL)
        self.assertNotIn("Component databases", rows)

    def test_missing_database_of_a_disabled_inactive_unit_is_not_a_failure(self):
        for rel in ("proc/597", "run/postgresql/.s.PGSQL.5432.lock", "var/run/postgresql/.s.PGSQL.5432.lock"):
            self.sim.remove(rel)
        self.sim.set_unit("unifi-directory", "inactive", "disabled")
        self.assertEqual(rows_of(self.section())["unifi-directory"].status, Status.NA)
        self.sim.set_unit("unifi-directory", "inactive", "enabled")
        self.assertEqual(rows_of(self.section())["unifi-directory"].status, Status.FAIL)

    def test_unproven_mapping_of_several_clusters_is_unknown_and_nothing_else(self):
        result = self.sim.run()
        self.assertEqual(result.counts(), (0, 0))
        self.assertEqual(result.unknowns(), 1)
        self.assertEqual(result.rc, 1)
        self.assertIn("no component is proven to use one", result.out)
        self.assertIn("which one serves a component is not proven", result.out)
        self.assertNotIn("listener port not detected", result.out)
        self.assertNotIn("not determinable", result.out)


class MappingTest(SimTestCase):
    """systemd dependencies and proven SQL connections are separate evidence; only proof judges databases."""

    TCP_APPS = 'ESTAB 0 0 127.0.0.1:41000 127.0.0.1:5434 users:(("ulp-go",pid=700,fd=9))\n'
    TCP_MAIN = 'ESTAB 0 0 127.0.0.1:41000 127.0.0.1:5432 users:(("ulp-go",pid=700,fd=9))\n'

    def setUp(self):
        super().setUp()
        self.sim.set_6024_layout()
        self.sim.set_unit("ulp-go")

    def props(self, text, unit="ulp-go", pid=700):
        self.sim.write(f"units/{unit}.props", f"MainPID={pid}\n{text}")

    def rows(self, **extra):
        ctx = make_context(self.sim, extra=extra or None)
        postgresql.build(ctx)
        return rows_of(pgmap.build(ctx))

    def test_after_only_is_not_a_proven_connection(self):
        self.props("After=network.target postgresql@14-main.service\n")
        rows = self.rows()
        row = rows["ulp-go → 14-main"]
        self.assertEqual(row.status, Status.UNKNOWN)
        self.assertIn("SQL connection not proven", row.note)
        self.assertIn("ordering only (After)", row.note)
        self.assertNotIn("ulp-go → 14-apps", rows)

    def test_requires_is_shown_as_dependency_but_still_not_a_connection(self):
        self.props("Requires=postgresql@14-main.service\nAfter=postgresql@14-main.service\n")
        row = self.rows()["ulp-go → 14-main"]
        self.assertEqual(row.status, Status.UNKNOWN)
        self.assertIn("dependency (Requires, After)", row.note)

    def test_running_component_requiring_a_down_cluster_fails(self):
        self.props("Requires=postgresql@14-main.service\n")
        self.sim.set_unit("postgresql@14-main", "failed")
        row = self.rows()["ulp-go → 14-main"]
        self.assertEqual(row.status, Status.FAIL)
        self.assertIn("postgresql@14-main is not running", row.note)

    def test_after_on_a_down_cluster_or_a_stopped_component_does_not_fail(self):
        self.sim.set_unit("postgresql@14-main", "failed")
        self.props("After=postgresql@14-main.service\n")
        self.assertEqual(self.rows()["ulp-go → 14-main"].status, Status.UNKNOWN)
        self.props("Requires=postgresql@14-main.service\n")
        self.sim.set_unit("ulp-go", "inactive")
        self.assertEqual(self.rows()["ulp-go → 14-main"].status, Status.UNKNOWN)

    def test_established_connection_proves_the_cluster_and_checks_its_databases(self):
        self.props("After=postgresql@14-main.service\n")
        self.sim.write("ss.estab.out", self.TCP_APPS)
        rows = self.rows()
        proven = rows["ulp-go → 14-apps"]
        self.assertEqual(proven.status, Status.OK)
        self.assertIn("connection proven: established TCP connection of pid 700", proven.note)
        self.assertEqual(rows["ulp-go → 14-main"].status, Status.UNKNOWN)

    def test_one_proven_component_does_not_hide_an_unmapped_active_component(self):
        self.props("")
        self.sim.set_unit("ucs-agent")
        self.props("", unit="ucs-agent", pid=701)
        self.sim.write("ss.estab.out", self.TCP_APPS)
        rows = self.rows()
        self.assertEqual(rows["ulp-go → 14-apps"].status, Status.OK)
        self.assertEqual(rows["Unmapped components"].status, Status.UNKNOWN)
        self.assertIn("ucs-agent", rows["Unmapped components"].note)

    def test_proven_mapping_with_a_missing_database_fails_on_that_cluster_only(self):
        self.props("After=postgresql@14-main.service\n")
        self.sim.write("ss.estab.out", self.TCP_MAIN)
        rows = self.rows()
        self.assertEqual(rows["ulp-go → 14-main"].status, Status.FAIL)
        self.assertIn("database ulp-go, ulp-go-syslog is missing in cluster 14-main", rows["ulp-go → 14-main"].note)

    def test_unproven_mapping_never_judges_databases(self):
        self.props("After=postgresql@14-main.service\n")
        self.assertFalse([r for r in self.rows().values() if r.status in (Status.FAIL, Status.OK)])

    def test_unix_socket_connection_is_proven_through_the_peer_socket(self):
        self.props("")
        self.sim.write(
            "ss.unix.out",
            'u_str ESTAB 0 0 * 9001 * 9002 users:(("ulp-go",pid=700,fd=9))\n'
            'u_str ESTAB 0 0 /var/run/postgresql/.s.PGSQL.5434 9002 * 9001 users:(("postgres",pid=609,fd=11))\n',
        )
        row = self.rows()["ulp-go → 14-apps"]
        self.assertEqual(row.status, Status.OK)
        self.assertIn("ss -xp", row.note)

    def test_connection_of_another_process_is_no_evidence(self):
        self.props("After=postgresql@14-apps.service\n")
        self.sim.write("ss.estab.out", self.TCP_APPS.replace("pid=700", "pid=999"))
        self.assertEqual(self.rows()["ulp-go → 14-apps"].status, Status.UNKNOWN)

    def test_without_ss_the_readable_proc_tables_serve_as_evidence(self):
        self.props("")
        proc = Path(self.sim.fx, "proc", "700", "fd")
        proc.mkdir(parents=True)
        (proc / "3").symlink_to("socket:[555]")
        self.sim.write(
            "proc/net/tcp",
            "  sl  local_address rem_address   st tx_queue rx_queue tr tm->when retrnsmt uid timeout inode\n"
            "   0: 0100007F:A000 0100007F:153A 01 00000000:00000000 00:00000000 00000000 0 0 555 1 0\n",
        )
        ctx = make_context(self.sim)
        postgresql.build(ctx)
        ctx.runner = FakeRunner(lambda _argv: ProbeResult("NOT_RUN", reason="not found"))
        row = rows_of(pgmap.build(ctx))["ulp-go → 14-apps"]
        self.assertEqual(row.status, Status.OK)
        self.assertIn("/proc/net", row.note)

    def test_pgport_in_the_process_environment_is_a_connection_setting(self):
        self.props("")
        self.sim.write("proc/700/environ", "LANG=C\0PGPORT=5434\0")
        row = self.rows()["ulp-go → 14-apps"]
        self.assertEqual(row.status, Status.OK)
        self.assertIn("setting proven: PGPORT=5434", row.note)

    def test_pgport_with_a_remote_pghost_is_no_evidence_for_the_local_cluster(self):
        self.props("")
        self.sim.write("proc/700/environ", "PGHOST=db.example.net\0PGPORT=5434\0")
        self.assertNotIn("ulp-go → 14-apps", self.rows())

    def test_components_without_any_reference_give_one_fact(self):
        rows = self.rows()
        self.assertEqual([k for k in rows if "→" in k], [])
        self.assertIn("Mapping", rows)

    def test_unreadable_unit_properties_are_unknown(self):
        self.sim.touch("ctl/fail")
        self.assertEqual(self.rows()["Mapping"].status, Status.UNKNOWN)


if __name__ == "__main__":
    unittest.main()
