#!/usr/bin/env python3
#
# tests/python/test_zipapp.py
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

"""Builds diagnostics.pyz from the source tree and runs it against a simulated root.

A module missing from the archive or a relative import that fails inside a zipapp breaks here,
not only in the image build.
"""

import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

from support import DOCKER, REPO, SimTestCase

BASH = shutil.which("bash") or "/bin/bash"
LIB = str(Path(DOCKER, "lib", "diagnostics-pyz.sh"))


def build(out, tz="UTC", environment=None):
    env = dict(os.environ, PYTHON=sys.executable, TZ=tz)
    env.update(environment or {})
    script = 'source "$1"; build_diagnostics_pyz "$2" "$3"'
    return subprocess.run(
        [BASH, "-c", script, "_", LIB, REPO, out],
        check=False,
        env=env,
        stdin=subprocess.DEVNULL,
        capture_output=True,
        text=True,
        timeout=120,
    )


class ZipappTest(SimTestCase):
    def setUp(self):
        super().setUp()
        self.out = str(Path(self.sim.dir, "dist", "diagnostics.pyz"))
        proc = build(self.out)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.sha = proc.stdout.strip()

    def run_pyz(self, *args, **env):
        # cwd outside the repository and no PYTHONPATH: only the archive can supply the package.
        environ = self.sim.environ(env)
        return subprocess.run(
            [sys.executable, self.out, *list(args)],
            check=False,
            cwd=self.sim.dir,
            env=environ,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=120,
        )

    def test_build_prints_the_sha256_of_the_archive(self):
        with Path(self.out).open("rb") as handle:
            self.assertEqual(hashlib.sha256(handle.read()).hexdigest(), self.sha)

    def test_archive_is_executable_with_the_env_python3_shebang(self):
        self.assertTrue(os.access(self.out, os.X_OK))
        with Path(self.out).open("rb") as handle:
            self.assertEqual(handle.readline().strip(), b"#!/usr/bin/env python3")

    def test_archive_holds_every_module_and_no_caches_or_tests(self):
        package = str(Path(DOCKER, "uos_diagnostics"))
        expected = set()
        for root, dirs, names in os.walk(package):
            dirs[:] = [d for d in dirs if d != "__pycache__"]
            for name in names:
                if name.endswith(".py"):
                    expected.add(os.path.relpath(str(Path(root, name)), DOCKER).replace(os.sep, "/"))
        names = zipfile.ZipFile(self.out).namelist()
        files = {n for n in names if not n.endswith("/")}
        self.assertEqual(files, expected | {"__main__.py"})
        self.assertFalse([n for n in names if "__pycache__" in n or n.endswith(".pyc") or "tests" in n.split("/")])

    def test_build_is_reproducible_across_time_zones_and_source_mtimes(self):
        other = str(Path(self.sim.dir, "dist2", "diagnostics.pyz"))
        proc = build(other, tz="Pacific/Auckland")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertEqual(proc.stdout.strip(), self.sha)
        with Path(self.out).open("rb") as a, Path(other).open("rb") as b:
            self.assertEqual(a.read(), b.read())

    def test_partial_source_copy_failure_returns_error_without_archive_or_digest(self):
        fake_bin = Path(self.sim.dir, "fake-bin")
        fake_bin.mkdir()
        fake_cp = fake_bin / "cp"
        fake_cp.write_text(
            "#!/bin/sh\n"
            'if [ "$1" = "--parents" ]; then\n'
            "    shift\n"
            '    target="$2"\n'
            "    shift 2\n"
            '    /bin/cp --parents -t "$target" "$1" || exit $?\n'
            "    exit 1\n"
            "fi\n"
            'exec /bin/cp "$@"\n',
            encoding="utf-8",
        )
        fake_cp.chmod(0o755)
        out = Path(self.sim.dir, "failed", "diagnostics.pyz")

        proc = build(
            str(out),
            environment={"PATH": f"{fake_bin}:{os.environ['PATH']}", "TMPDIR": self.sim.dir},
        )

        self.assertNotEqual(proc.returncode, 0, proc.stdout + proc.stderr)
        self.assertEqual(proc.stdout, "")
        self.assertFalse(out.exists())
        self.assertEqual(list(Path(self.sim.dir).glob("diagnostics-pyz.*")), [])

    def test_help_runs_from_the_archive(self):
        proc = self.run_pyz("--help")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertTrue(proc.stdout.startswith("usage: diagnostics"))

    def test_unknown_argument_exits_64(self):
        self.assertEqual(self.run_pyz("--bogus").returncode, 64)

    def test_run_against_a_simulated_root_prints_the_summary(self):
        proc = self.run_pyz()
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertIn("All checks passed.", proc.stdout)
        self.assertRegex(proc.stdout, r"Failures\s*:\s*0")

    def test_findings_exit_1_with_the_summary(self):
        self.sim.remove("persistent")
        proc = self.run_pyz()
        self.assertEqual(proc.returncode, 1, proc.stdout + proc.stderr)
        self.assertRegex(proc.stdout, r"Failures\s*:\s*[1-9]")


class MissingModuleTest(unittest.TestCase):
    def test_a_missing_module_fails_the_archive_run(self):
        work = tempfile.mkdtemp(prefix="uosdiag-pyz-")
        self.addCleanup(shutil.rmtree, work, ignore_errors=True)
        out = str(Path(work, "diagnostics.pyz"))
        self.assertEqual(build(out).returncode, 0)
        broken = str(Path(work, "broken.pyz"))
        with zipfile.ZipFile(out) as src, zipfile.ZipFile(broken, "w") as dst:
            for info in src.infolist():
                if info.filename != "uos_diagnostics/render.py":
                    dst.writestr(info, src.read(info.filename))
        proc = subprocess.run([sys.executable, broken, "--help"], cwd=work, capture_output=True, text=True, check=False)
        self.assertNotEqual(proc.returncode, 0)


if __name__ == "__main__":
    unittest.main()
