#!/usr/bin/env python3
#
# tests/python/test_data_paths.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""MongoDB unit/port/data-path detection and persistence of the detected data directories."""

import os
import shutil
import unittest
from pathlib import Path
from unittest import mock

from support import VOLUMES, FakeRunner, SimTestCase, make_context, rows_of
from uos_diagnostics.checks import environment, listeners, ownership, postgresql, services, volumes
from uos_diagnostics.detect import detect_mongo
from uos_diagnostics.model import Status
from uos_diagnostics.probe import EXIT, OK, TIMEOUT, ProbeResult
from uos_diagnostics.rootfs import RootFS
from uos_diagnostics.systemd import Systemd


def systemd_with(units):
    """units: name -> unit file text; every listed unit is active, all others missing."""

    def handler(argv):
        unit = argv[2].replace(".service", "")
        if unit not in units:
            return ProbeResult(EXIT, 1, reason="exit status 1")
        return ProbeResult(OK, 0, units[unit] if argv[1] == "cat" else "active")

    return Systemd(FakeRunner(handler))


class MongoDetectionTest(SimTestCase):
    def detect(self, units):
        return detect_mongo(RootFS(self.sim.fx), systemd_with(units))

    def test_port_and_dbpath_from_execstart(self):
        info = self.detect({"unifi-mongodb": "ExecStart=/usr/bin/mongod --port 27117 --dbpath /data/db\n"})
        self.assertEqual((info.unit, info.port, info.data_dir), ("unifi-mongodb", 27117, "/data/db"))
        self.assertEqual(info.port_source, "unit ExecStart")

    def test_equals_form_and_exec_prefix_characters(self):
        info = self.detect({"unifi-mongodb": "ExecStart=-/usr/bin/mongod --port=27018 --dbpath=/x/db\n"})
        self.assertEqual((info.port, info.data_dir), (27018, "/x/db"))

    def test_yaml_config_named_in_execstart(self):
        self.sim.write("etc/custom.conf", "net:\n  bindIp: 127.0.0.1\n  port: 27999\nstorage:\n  dbPath: /srv/mdb\n")
        info = self.detect({"unifi-mongodb": "ExecStart=/usr/bin/mongod --config /etc/custom.conf\n"})
        self.assertEqual((info.port, info.data_dir, info.port_source), (27999, "/srv/mdb", "/etc/custom.conf"))

    def test_ini_config_named_by_the_unit_cat(self):
        self.sim.write("etc/mongodb.conf", "port = 27020\ndbpath=/var/lib/mongo-x\n")
        info = self.detect({"unifi-mongodb": "ExecStart=/usr/bin/mongod\n"})
        self.assertEqual((info.unit, info.port, info.data_dir), ("unifi-mongodb", 27020, "/var/lib/mongo-x"))

    def test_a_unit_named_mongodb_is_not_a_fallback(self):
        info = self.detect({"mongodb": ""})
        self.assertFalse(info.unit_found)

    def test_data_dir_from_directory_content(self):
        self.sim.remove("data/unifi/data/db")
        info = self.detect({"unifi-mongodb": ""})
        self.assertEqual((info.port, info.data_dir, info.data_source), (None, None, ""))
        self.sim.write("data/unifi/data/db/WiredTiger.wt", "x")
        info = self.detect({"unifi-mongodb": ""})
        self.assertEqual((info.data_dir, info.data_source), ("/data/unifi/data/db", "directory content"))

    def test_nothing_detectable_is_none_not_a_guess(self):
        self.sim.remove("data/unifi/data/db")
        info = self.detect({})
        self.assertEqual((info.unit, info.unit_found, info.port, info.data_dir), ("unifi-mongodb", False, None, None))

    def test_garbage_port_is_ignored(self):
        info = self.detect({"unifi-mongodb": "ExecStart=/usr/bin/mongod --port abc\n"})
        self.assertIsNone(info.port)


class Detected6xTest(SimTestCase):
    def test_environment_facts_show_detected_values(self):
        facts = {r.label: r.value for r in environment.build(make_context(self.sim)).rows}
        self.assertIn("27117", facts["MongoDB port"])
        self.assertIn("/data/unifi/data/db", facts["MongoDB data"])
        self.assertIn("postgresql@14-apps", facts["PostgreSQL instance"])
        self.assertEqual(facts["MongoDB unit"], "unifi-mongodb")

    def test_mongo_listener_checked_on_the_detected_port(self):
        rows = rows_of(listeners.build(make_context(self.sim)))
        self.assertEqual(rows["27117/tcp"].status, Status.OK)

    def test_mongo_listener_missing_while_unit_active_is_fail(self):
        self.sim.write("ss.out", "tcp LISTEN 0 4096 0.0.0.0:443 0.0.0.0:*\n")
        rows = rows_of(listeners.build(make_context(self.sim)))
        self.assertEqual(rows["27117/tcp"].status, Status.FAIL)

    def test_no_mongo_listener_row_when_the_port_is_not_detected(self):
        self.sim.set_unit("unifi-mongodb", cat="[Service]\nExecStart=/usr/bin/mongod\n")
        self.assertNotIn("27117/tcp", rows_of(listeners.build(make_context(self.sim))))

    def test_other_port_is_followed_not_hardcoded(self):
        self.sim.set_unit("unifi-mongodb", cat="[Service]\nExecStart=/usr/bin/mongod --port 28000\n")
        self.sim.write("ss.out", "tcp LISTEN 0 4096 127.0.0.1:28000 0.0.0.0:*\n")
        self.assertEqual(rows_of(listeners.build(make_context(self.sim)))["28000/tcp"].status, Status.OK)

    def test_persistence_ok_when_data_dirs_are_on_mounted_volumes(self):
        rows = rows_of(volumes.build(make_context(self.sim)))
        self.assertEqual(rows["MongoDB data dir"].status, Status.OK)
        self.assertIn("on volume /data", rows["MongoDB data dir"].note)
        self.assertEqual(rows["PostgreSQL data dir"].status, Status.OK)

    def test_persistence_warns_when_the_volume_is_not_mounted(self):
        self.sim.set_mounts([v for v in VOLUMES if v != "data"])
        section = volumes.build(make_context(self.sim))
        rows = rows_of(section)
        self.assertEqual(rows["Application data"].status, Status.WARN)
        self.assertNotIn("MongoDB data dir", rows)
        self.assertEqual(len([r for r in section.rows if r.status == Status.WARN]), 1)
        self.assertEqual(rows["PostgreSQL data dir"].status, Status.OK)

    def test_unmounted_postgres_volume_warns_once(self):
        self.sim.set_mounts([v for v in VOLUMES if v != "var/lib/postgresql"])
        section = volumes.build(make_context(self.sim))
        warns = [r for r in section.rows if r.status == Status.WARN]
        self.assertEqual(len(warns), 1)
        self.assertEqual(warns[0].label, "PostgreSQL data")

    def test_persistence_is_unknown_when_the_mount_state_is_unknown(self):
        def handler(argv):
            if argv[0] == "mountpoint":
                return ProbeResult(TIMEOUT, reason="timed out after 5s")
            return ProbeResult(OK, 0, "")

        rows = rows_of(volumes.build(make_context(self.sim, FakeRunner(handler))))
        self.assertEqual(rows["MongoDB data dir"].status, Status.UNKNOWN)

    def test_data_dir_outside_every_volume_warns(self):
        self.sim.set_unit("unifi-mongodb", cat="[Service]\nExecStart=/usr/bin/mongod --port 27117 --dbpath /opt/db\n")
        rows = rows_of(volumes.build(make_context(self.sim)))
        self.assertEqual(rows["MongoDB data dir"].status, Status.WARN)

    def test_symlink_escaping_the_volume_is_not_ok(self):

        outside = str(Path(self.sim.fx, "opt/db"))
        Path(outside).mkdir(parents=True)
        shutil.rmtree(str(Path(self.sim.fx, "data/unifi/data/db")))
        Path(str(Path(self.sim.fx, "data/unifi/data/db"))).symlink_to("/opt/db")
        rows = rows_of(volumes.build(make_context(self.sim)))
        self.assertEqual(rows["MongoDB data dir"].status, Status.WARN)

    def test_symlink_inside_a_mounted_volume_is_ok_and_shown(self):

        shutil.rmtree(str(Path(self.sim.fx, "data/unifi/data/db")))
        Path(str(Path(self.sim.fx, "data/real-db"))).mkdir(parents=True)
        Path(str(Path(self.sim.fx, "data/unifi/data/db"))).symlink_to("../../real-db")
        row = rows_of(volumes.build(make_context(self.sim)))["MongoDB data dir"]
        self.assertEqual(row.status, Status.OK)
        self.assertIn("resolves to /data/real-db", row.note)

    def test_unreadable_unused_mongo_directory_is_unknown(self):

        target = str(Path(self.sim.fx, "var/lib/mongodb"))
        real_iterdir = Path.iterdir

        def iterdir(self):
            if str(self) == target:
                raise PermissionError(13, "denied")
            return real_iterdir(self)

        with mock.patch.object(Path, "iterdir", iterdir):
            row = rows_of(volumes.build(make_context(self.sim)))["Unused MongoDB path"]
        self.assertEqual(row.status, Status.UNKNOWN)
        self.assertIn("not readable", row.note)

    def test_psql_runs_without_psqlrc(self):
        calls = []

        def handler(argv):
            calls.append(argv)
            return ProbeResult(OK, 0, "")

        make_ctx = make_context(self.sim, FakeRunner(handler))

        postgresql.build(make_ctx)
        psql = [c for c in calls if c and c[0] == "runuser"]
        self.assertTrue(psql and "-X" in psql[0])

    def test_healthy_6x_is_clean(self):
        result = self.sim.run()
        self.assertEqual((result.rc, result.counts()), (0, (0, 0)))
        self.assertFalse(result.has("postgresql@14-main"))


class RunningMongoTest(SimTestCase):
    """The real 6.0.24 layout: /etc/mongodb.conf names /var/lib/mongodb, mongod writes to /data/unifi/data/db."""

    def setUp(self):
        super().setUp()
        self.sim.set_6024_layout()

    def facts(self):
        return {r.label: r.value for r in environment.build(make_context(self.sim)).rows}

    def test_running_process_outranks_the_config_file(self):
        value = self.facts()["MongoDB data"]
        self.assertEqual(value, "/data/unifi/data/db (mongod[275] --dbpath)")

    def test_port_comes_from_the_listener_of_the_process(self):
        self.assertEqual(self.facts()["MongoDB port"], "27117 (listener of mongod[275])")
        rows = rows_of(listeners.build(make_context(self.sim)))
        self.assertEqual(rows["27117/tcp"].status, Status.OK)
        self.assertNotIn("MongoDB (internal)", rows)

    def test_port_without_any_listener_stays_unknown(self):
        self.sim.write("ss.out", "tcp LISTEN 0 4096 0.0.0.0:443 0.0.0.0:*\n")
        rows = rows_of(listeners.build(make_context(self.sim)))
        self.assertEqual(rows["MongoDB (internal)"].status, Status.UNKNOWN)

    def test_arguments_name_port_and_dbpath_directly(self):
        self.sim.add_process(275, "/usr/bin/mongod", "--dbpath=/data/x/db", "--port", "27200")
        self.assertEqual(self.facts()["MongoDB port"], "27200 (mongod[275] --port)")
        self.assertIn("/data/x/db (mongod[275] --dbpath)", self.facts()["MongoDB data"])

    def test_config_named_by_the_process_is_read(self):
        self.sim.write("etc/unifi/mongod.conf", "net:\n  port: 27117\nstorage:\n  dbPath: /data/unifi/data/db\n")
        self.sim.add_process(275, "/usr/bin/mongod", "--config", "/etc/unifi/mongod.conf")
        facts = self.facts()
        self.assertEqual(facts["MongoDB data"], "/data/unifi/data/db (mongod[275] config /etc/unifi/mongod.conf)")
        self.assertIn("27117 (mongod[275] config", facts["MongoDB port"])

    def test_mongod_lock_names_the_directory_of_a_bare_process(self):
        self.sim.add_process(275, "/usr/bin/mongod")
        self.sim.write("data/unifi/data/db/mongod.lock", "275\n")
        self.assertEqual(self.facts()["MongoDB data"], "/data/unifi/data/db (mongod[275] mongod.lock)")

    def test_mongod_lock_search_over_its_entry_cap_is_unknown_not_ok(self):
        self.sim.add_process(275, "/usr/bin/mongod")
        for rel in ("etc/mongodb.conf", "units/unifi-mongodb.cat", "var/lib/mongodb", "data/unifi/data/db"):
            self.sim.remove(rel)
        for index in range(6):
            self.sim.write(f"data/many/d{index}/x", "")
        with mock.patch("uos_diagnostics.running.MONGO_SCAN_ENTRIES", 3):
            info = detect_mongo(RootFS(self.sim.fx), Systemd(FakeRunner(lambda _argv: ProbeResult(OK, 0, "active"))))
            rows = rows_of(volumes.build(make_context(self.sim)))
        self.assertFalse(info.scan_complete)
        self.assertIsNone(info.data_dir)
        self.assertEqual(rows["MongoDB data dir"].status, Status.UNKNOWN)

    def test_config_file_is_only_the_fallback_without_a_process(self):
        self.sim.remove("proc/275")
        self.assertEqual(self.facts()["MongoDB data"], "/var/lib/mongodb (/etc/mongodb.conf)")

    def test_compose_target_without_active_data_is_not_the_data_location(self):
        section = volumes.build(make_context(self.sim))
        rows = rows_of(section)
        self.assertNotIn("MongoDB data", rows)
        self.assertNotIn("PostgreSQL data", rows)
        self.assertEqual(rows["Unused MongoDB path"].status, Status.NA)
        self.assertIn("data in /data/unifi/data/db", rows["Unused MongoDB path"].note)
        unused = rows["Unused PostgreSQL path"]
        self.assertEqual(unused.status, Status.NA)
        self.assertIn("not used by the running servers", unused.note)

    def test_persistence_and_free_space_refer_to_the_active_directories(self):
        self.sim.write("df.map", f"{self.sim.fx}/data/unifi/data/db 20000000\n")
        rows = rows_of(volumes.build(make_context(self.sim)))
        mongo = rows["MongoDB data dir"]
        self.assertEqual(mongo.status, Status.OK)
        self.assertIn("/data/unifi/data/db on volume /data; 19531 MB free", mongo.note)
        for name in ("14-apps", "14-main"):
            row = rows[f"PostgreSQL data dir ({name})"]
            self.assertEqual(row.status, Status.OK)
            self.assertIn(f"/data/postgresql/14/{name[3:]}/data on volume /data", row.note)

    def test_postgres_below_var_lib_still_uses_that_volume(self):
        self.sim.write("var/lib/postgresql/14/apps/data/PG_VERSION", "14\n")
        self.sim.write("var/lib/postgresql/14/apps/data/postmaster.pid", "609\n/var/lib/postgresql/14/apps/data\n")
        self.sim.add_process(609, "/usr/lib/postgresql/14/bin/postgres", "-D", "/var/lib/postgresql/14/apps/data")
        self.sim.remove("run/postgresql")
        self.sim.remove("var/run/postgresql")
        rows = rows_of(volumes.build(make_context(self.sim)))
        self.assertNotIn("Unused PostgreSQL path", rows)
        self.assertEqual(rows["PostgreSQL data"].status, Status.OK)

    def test_unused_pg_path_with_files_warns(self):
        self.sim.write("var/lib/postgresql/leftover", "x")
        row = rows_of(volumes.build(make_context(self.sim)))["Unused PostgreSQL path"]
        self.assertEqual(row.status, Status.WARN)
        self.assertIn("not in use", row.note)
        hints = " ".join(d.text for d in row.details)
        self.assertIn("no running PostgreSQL server uses", hints)
        self.assertIn("keep it", hints)

    def test_unreadable_unused_pg_path_is_unknown(self):
        target = str(Path(self.sim.fx, "var/lib/postgresql"))
        real_iterdir = Path.iterdir

        def iterdir(self):
            if str(self) == target:
                raise PermissionError(13, "denied")
            return real_iterdir(self)

        with mock.patch.object(Path, "iterdir", iterdir):
            row = rows_of(volumes.build(make_context(self.sim)))["Unused PostgreSQL path"]
        self.assertEqual(row.status, Status.UNKNOWN)

    def test_a_process_without_data_information_falls_back_with_the_source_shown(self):
        self.sim.remove("etc/mongodb.conf")
        self.sim.add_process(275, "/usr/bin/mongod")
        self.assertEqual(self.facts()["MongoDB data"], "/data/unifi/data/db (directory content)")

    def test_a_relative_dbpath_is_not_trusted(self):
        self.sim.add_process(275, "/usr/bin/mongod", "--dbpath", "../escape")
        self.assertNotIn("escape", self.facts()["MongoDB data"])

    def test_services_check_each_running_cluster_unit(self):
        rows = rows_of(services.build_supporting(make_context(self.sim)))
        self.assertEqual(rows["PostgreSQL (14-apps)"].status, Status.OK)
        self.assertEqual(rows["PostgreSQL (14-main)"].status, Status.OK)
        self.sim.set_unit("postgresql@14-main", "inactive", "enabled")
        rows = rows_of(services.build_supporting(make_context(self.sim)))
        self.assertEqual(rows["PostgreSQL (14-main)"].status, Status.FAIL)
        self.assertEqual(rows["PostgreSQL (14-apps)"].status, Status.OK)


class OwnershipTest(SimTestCase):
    """Numeric owner, user resolution and expected service user of active data dirs and log files."""

    ORPHAN = (10100, 104)
    MAIN = "/data/postgresql/14/main/data"

    def setUp(self):
        super().setUp()
        self.sim.set_6024_layout()
        for name in ("main", "apps"):
            self.sim.write(f"var/log/postgresql/postgresql-14-{name}.log")

    def add_user(self, name, uid):
        passwd = Path(self.sim.fx, "etc/passwd")
        passwd.write_text(passwd.read_text() + f"{name}:x:{uid}:{uid}::/:/bin/false\n")

    def rows(self):
        return rows_of(ownership.build(make_context(self.sim)))

    def test_matching_owner_of_every_active_path_is_ok(self):
        rows = self.rows()
        for label in ("PostgreSQL 14-main data", "PostgreSQL 14-main log", "PostgreSQL 14-apps data", "MongoDB data"):
            with self.subTest(label=label):
                self.assertEqual(rows[label].status, Status.OK)
        self.assertNotIn("Unused files", rows)

    def test_unresolvable_uid_on_the_active_data_dir_fails_with_path_and_ids(self):
        for rel in (self.MAIN, self.MAIN + "/PG_VERSION"):
            self.sim.chown_sim(rel, *self.ORPHAN)
        rows = self.rows()
        row = rows["PostgreSQL 14-main data"]
        self.assertEqual(row.status, Status.FAIL)
        self.assertIn("10100:104", row.note)
        self.assertIn(self.MAIN, row.note)
        self.assertIn("does not resolve", row.note)
        hints = " ".join(d.text for d in row.details)
        self.assertIn("postgres (uid", hints)
        self.assertIn("carried over from an install where the service user had another uid", hints)
        self.assertIn("correct the owner of the affected paths only", hints)
        self.assertNotIn("chown -R", hints)
        self.assertEqual(rows["PostgreSQL 14-apps data"].status, Status.OK)

    def test_unresolvable_uid_on_the_configured_log_file_fails(self):
        self.sim.chown_sim("/var/log/postgresql/postgresql-14-main.log", *self.ORPHAN)
        rows = self.rows()
        self.assertEqual(rows["PostgreSQL 14-main log"].status, Status.FAIL)
        self.assertIn("/var/log/postgresql/postgresql-14-main.log", rows["PostgreSQL 14-main log"].note)
        self.assertEqual(rows["PostgreSQL 14-main data"].status, Status.OK)

    def test_there_is_no_uid_threshold_low_and_high_uids_are_judged_by_the_service_user(self):
        for uid, known in ((55, False), (55, True), (10100, True)):
            with self.subTest(uid=uid, known=known):
                self.sim.write("etc/passwd", Path(self.sim.fx, "etc/passwd").read_text().split("legacy")[0])
                if known:
                    self.add_user("legacy", uid)
                self.sim.chown_sim(self.MAIN, uid, 104)
                row = self.rows()["PostgreSQL 14-main data"]
                self.assertEqual(row.status, Status.FAIL)
                self.assertIn("differs from postgres" if known else "does not resolve", row.note)

    def test_a_high_uid_that_is_the_service_user_is_ok(self):
        self.sim.write("etc/passwd", "postgres:x:10100:104::/:/bin/false\nunifi:x:10101:104::/:/bin/false\n")
        self.sim.write("etc/group", "postgres:x:104:\n")
        for rel in (self.MAIN, self.MAIN + "/PG_VERSION", "/data/postgresql/14/apps/data"):
            self.sim.chown_sim(rel, 10100, 104)
        self.sim.chown_sim("/data/postgresql/14/apps/data/PG_VERSION", 10100, 104)
        for rel in ("/var/log/postgresql/postgresql-14-main.log", "/var/log/postgresql/postgresql-14-apps.log"):
            self.sim.chown_sim(rel, 10100, 104)
        rows = self.rows()
        self.assertEqual(rows["PostgreSQL 14-main data"].status, Status.OK)
        self.assertEqual(rows["PostgreSQL 14-main log"].status, Status.OK)

    def test_unresolvable_gid_alone_only_warns(self):
        self.sim.chown_sim(self.MAIN, os.getuid(), 4242)
        self.sim.chown_sim(self.MAIN + "/PG_VERSION", os.getuid(), 4242)
        self.assertEqual(self.rows()["PostgreSQL 14-main data"].status, Status.WARN)

    def test_old_and_unused_files_warn_instead_of_fail(self):
        for name in ("postgresql-14-main.log.1", "preseed.log", "startup.log"):
            self.sim.write(f"var/log/postgresql/{name}")
            self.sim.chown_sim(f"/var/log/postgresql/{name}", *self.ORPHAN)
        self.sim.write("var/log/postgresql/root-helper.log")
        self.sim.chown_sim("/var/log/postgresql/root-helper.log", 0, 0)
        self.sim.write("data/postgresql/13/main/data/PG_VERSION", "13\n")
        self.sim.chown_sim("/data/postgresql/13/main/data/PG_VERSION", *self.ORPHAN)
        rows = self.rows()
        row = rows["Unused files"]
        self.assertEqual(row.status, Status.WARN)
        self.assertIn("4 old or unused path(s)", row.note)
        self.assertIn("preseed.log 10100:104", row.note)
        self.assertNotIn("root-helper", row.note)
        self.assertEqual(rows["PostgreSQL 14-main log"].status, Status.OK)
        self.assertFalse([r for r in rows.values() if r.status is Status.FAIL])

    def test_expected_user_missing_is_unknown_not_ok(self):
        self.sim.write("etc/passwd", "root:x:0:0::/root:/bin/sh\n")
        self.sim.chown_sim(self.MAIN, 33, 33)
        row = self.rows()["PostgreSQL 14-main data"]
        self.assertEqual(row.status, Status.UNKNOWN)
        self.assertNotIn("✔", row.note)

    def test_unreadable_passwd_is_unknown(self):
        self.sim.remove("etc/passwd")
        self.assertEqual(self.rows()["Owners"].status, Status.UNKNOWN)

    def test_clean_install_without_data_dirs_reports_a_fact(self):
        self.sim.remove("data")
        self.sim.remove("var/lib/postgresql")
        self.sim.remove("data/postgresql")
        rows = ownership.build(make_context(self.sim)).rows
        self.assertFalse([r for r in rows if getattr(r, "status", None) in (Status.FAIL, Status.WARN)])

    def test_mongod_data_dir_is_compared_with_the_process_uid(self):
        self.sim.chown_sim("/data/unifi/data/db", *self.ORPHAN)
        row = self.rows()["MongoDB data"]
        self.assertEqual(row.status, Status.FAIL)
        self.assertIn("/data/unifi/data/db is owned by 10100:104", row.note)
        for rel in ("/data/unifi/data/db", "/data/unifi/data/db/WiredTiger"):
            self.sim.chown_sim(rel, 10100, os.getgid())
        self.sim.write("proc/275/status", "Uid:\t10100\t10100\t10100\t10100\n")
        self.assertEqual(self.rows()["MongoDB data"].status, Status.OK)

    def test_mongod_log_path_comes_from_the_process_arguments(self):
        self.sim.add_process(
            275, "/usr/bin/mongod", "--dbpath", "/data/unifi/data/db", "--logpath", "/var/log/mongo.log"
        )
        self.assertNotIn("MongoDB log", self.rows())
        self.sim.write("var/log/mongo.log")
        self.assertEqual(self.rows()["MongoDB log"].status, Status.OK)
        self.sim.chown_sim("/var/log/mongo.log", *self.ORPHAN)
        row = self.rows()["MongoDB log"]
        self.assertEqual(row.status, Status.FAIL)
        self.assertIn("/var/log/mongo.log", row.note)

    def test_mongod_log_path_comes_from_the_named_config(self):
        self.sim.add_process(275, "/usr/bin/mongod", "--config", "/etc/m.conf")
        self.sim.write("etc/m.conf", "storage:\n  dbPath: /data/unifi/data/db\nsystemLog:\n  path: /var/log/m.log\n")
        self.sim.write("var/log/m.log")
        self.sim.chown_sim("/var/log/m.log", *self.ORPHAN)
        self.assertEqual(self.rows()["MongoDB log"].status, Status.FAIL)

    def test_stopped_mongod_takes_the_user_of_the_unit_and_unknown_without_one(self):
        self.sim.remove("proc/275")
        self.assertEqual(self.rows()["MongoDB data"].status, Status.OK)
        self.sim.set_unit("unifi-mongodb", cat="[Service]\nExecStart=/usr/bin/mongod --dbpath /data/unifi/data/db\n")
        row = self.rows()["MongoDB data"]
        self.assertEqual(row.status, Status.UNKNOWN)
        self.assertIn("expected service user not determinable", row.note)

    def test_the_check_never_changes_anything(self):
        calls = []

        def handler(argv):
            calls.append(argv)
            return ProbeResult(EXIT, 1, reason="exit status 1")

        self.sim.chown_sim(self.MAIN, *self.ORPHAN)
        ownership.build(make_context(self.sim, FakeRunner(handler)))
        self.assertFalse([c for c in calls if c and c[0] in ("chown", "chmod", "chgrp")])
        self.assertEqual(Path(self.sim.fx, "ctl", "mutations").exists(), False)

    def test_full_run_counts_the_failure(self):
        self.sim.chown_sim(self.MAIN, *self.ORPHAN)
        self.assertGreaterEqual(self.sim.run().counts()[0], 1)


if __name__ == "__main__":
    unittest.main()
