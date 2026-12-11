#!/usr/bin/env bash
#
# docker/lib/diagnostics-pyz.sh
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

# Builds the diagnostics zipapp with the standard library only; sourced by docker/build.sh and
# tests/python/test_zipapp.py. Defines functions only and sets no shell options.

# build_diagnostics_pyz <repo-root> <out-file>: writes the archive and prints its sha256.
# The package sources are staged with fixed mtimes, modes and order and TZ=UTC, so the same
# sources give the same bytes on every host. __pycache__ and tests stay out.
build_diagnostics_pyz() {
    local root="$1" out="$2" py="${PYTHON:-python3}" stage rc=0 digest
    stage="$(mktemp -d "${TMPDIR:-/tmp}/diagnostics-pyz.XXXXXX")" || return 1
    (
        set -o pipefail &&
        cd "$root/docker" &&
        mkdir "$stage/src" &&
        find uos_diagnostics -type f -name '*.py' ! -path '*/__pycache__/*' -print0 \
            | LC_ALL=C sort -z | xargs -0 cp --parents -t "$stage/src" &&
        cp zipapp-main.py "$stage/src/__main__.py" &&
        find "$stage/src" -type d -exec chmod 755 {} + &&
        find "$stage/src" -type f -exec chmod 644 {} + &&
        find "$stage/src" -exec touch -h -d '2000-01-01 00:00:00 UTC' {} + &&
        mkdir -p "$(dirname "$out")" &&
        rm -f "$out" &&
        TZ=UTC "$py" -m zipapp "$stage/src" -p '/usr/bin/env python3' -o "$out" &&
        chmod 755 "$out" &&
        # Verify what was built instead of trusting the build: no caches, no tests, entry present.
        "$py" - "$out" <<'PY'
import sys, zipfile
names = zipfile.ZipFile(sys.argv[1]).namelist()
bad = [n for n in names if "__pycache__" in n or n.endswith((".pyc", "diagnostics")) or n.startswith("tests")]
if bad or "__main__.py" not in names or "uos_diagnostics/cli.py" not in names:
    sys.exit("unexpected archive contents: %r" % (bad or "entry point missing"))
PY
        stage_rc=$?
        (( stage_rc == 0 )) || exit "$stage_rc"
    ) || rc=$?
    if ! rm -rf -- "$stage"; then
        (( rc != 0 )) || rc=1
    fi
    (( rc == 0 )) || return "$rc"
    digest="$(sha256sum "$out")" || return "$?"
    printf '%s\n' "${digest%% *}"
}
