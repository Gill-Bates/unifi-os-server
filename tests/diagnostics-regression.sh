#!/usr/bin/env bash
# Regression suite for docker/diagnostics.sh against mock programs; -v lists passes.
# DIAGNOSTICS_ROOT points the script's system paths into a fixture; FAIL or XPASS exits 1.

set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="${DIAGNOSTICS_UNDER_TEST:-$REPO/docker/diagnostics.sh}"
BUILD_SH="$REPO/docker/build.sh"
BASH_BIN="$(command -v bash)"
VERBOSE=0
[ "${1:-}" = "-v" ] && VERBOSE=1

WORK=""
cleanup() { local rc=$?; [ -n "$WORK" ] && rm -rf -- "${WORK:?}"; return "$rc"; }
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
WORK="$(mktemp -d "${TMPDIR:-/tmp}/diagnostics-regression.XXXXXX")" || exit 1

N_PASS=0; N_FAIL=0; N_XFAIL=0; N_XPASS=0
XFAIL_LIST=()
FX=""; OUT="$WORK/out"; RC=0
DUT="$SRC"
DIAG_ARGS=()
MOCKDIR="$WORK/mock"; TOOLDIR="$WORK/tools"; MOCKPATH="$MOCKDIR:$TOOLDIR"

# ---------------------------------------------------------------------------
# Assertions
# ---------------------------------------------------------------------------
chk() {   # chk <description> <command...>
    local desc="$1"; shift
    if "$@"; then N_PASS=$((N_PASS+1)); [ "$VERBOSE" -eq 1 ] && printf 'PASS   %s\n' "$desc"
    else N_FAIL=$((N_FAIL+1)); printf 'FAIL   %s\n' "$desc"; fi
}
xchk() {  # xchk <description> <gap> <command...>; the command states the DESIRED outcome
    local desc="$1" gap="$2"; shift 2
    if "$@"; then N_XPASS=$((N_XPASS+1)); printf 'XPASS  %s (gap closed; turn into a regular chk)\n' "$desc"
    else N_XFAIL=$((N_XFAIL+1)); XFAIL_LIST+=("$desc -- $gap"); [ "$VERBOSE" -eq 1 ] && printf 'XFAIL  %s\n' "$desc"; fi
}
has()   { grep -qF -- "$1" "$OUT"; }
lacks() { ! has "$1"; }
rc_is() { [ "$RC" -eq "$1" ]; }
count_is() { has "Failures  : $1" && has "Warnings  : $2"; }
row_then() { grep -A1 -F -- "$1" "$OUT" | grep -qF -- "$2"; }   # detail line directly below a row
no_escape() { ! grep -q $'\033' "$OUT"; }
has_escape() { grep -q $'\033' "$OUT"; }
fast_enough() { [ "$RC" -ne 124 ]; }
elapsed_le() { [ "$ELAPSED" -le "$1" ]; }
timed_run() { local t0=$SECONDS; run_diag "$@"; ELAPSED=$((SECONDS - t0)); }

# ---------------------------------------------------------------------------
# Script copy, tool box and mock programs
# ---------------------------------------------------------------------------
make_toolbox() {
    mkdir -p "$TOOLDIR" "$MOCKDIR"
    local t p
    for t in awk grep sed tr tail head cut cat date hostname uname uptime dpkg mktemp rm sort seq timeout sleep; do
        p="$(command -v "$t")" && ln -s "$p" "$TOOLDIR/$t"
    done
}

mock() { cat > "$MOCKDIR/$1"; chmod +x "$MOCKDIR/$1"; }

make_mocks() {
    mock systemctl <<'EOF'
#!/bin/bash
[ -e "$DIAG_FX/ctl/hang" ] && exec sleep 600
[ -e "$DIAG_FX/ctl/fail" ] && { echo "Failed to connect to system bus" >&2; exit 1; }
sub="$1"; shift; quiet=0; args=()
for a in "$@"; do [ "$a" = --quiet ] && quiet=1 || args+=("$a"); done
unit="${args[0]:-}"; unit="${unit%.service}"; f="$DIAG_FX/units/$unit"
field() { sed -n "s/^$1=//p" "$f"; }
case "$sub" in
  cat) [ -f "$f" ] ;;
  is-active) st=inactive; [ -f "$f" ] && st="$(field state)"
             [ "$quiet" -eq 0 ] && echo "$st"; [ "$st" = active ] ;;
  is-enabled) en=disabled; [ -f "$f" ] && en="$(field enabled)"; echo "$en"; [ "$en" = enabled ] ;;
  show) if [ -f "$f" ]; then field restarts; else echo 0; fi ;;
esac
EOF
    mock journalctl <<'EOF'
#!/bin/bash
[ -e "$DIAG_FX/journal/hang" ] && exec sleep 600
unit=""; n=100000
while [ $# -gt 0 ]; do
  case "$1" in -u) unit="$2"; shift ;; -n) n="$2"; shift ;; esac; shift
done
if [ -n "$unit" ]; then f="$DIAG_FX/journal/unit-$unit"; [ -f "$f" ] && tail -n "$n" "$f"; exit 0; fi
[ -e "$DIAG_FX/journal/global-fail" ] && { echo "Failed to open journal: Permission denied" >&2; exit 1; }
tail -n "$n" "$DIAG_FX/journal/global"
EOF
    mock ss <<'EOF'
#!/bin/bash
[ -e "$DIAG_FX/ss.hang" ] && exec sleep 600
[ -e "$DIAG_FX/ss.fail" ] && { echo "ss: netlink error" >&2; exit 1; }
cat "$DIAG_FX/ss.out"
EOF
    mock df <<'EOF'
#!/bin/bash
[ -e "$DIAG_FX/df.fail" ] && exit 1
path="${@: -1}"
kb="$(awk -v p="$path" '$1==p{print $2}' "$DIAG_FX/df.map")"; kb="${kb:-$(cat "$DIAG_FX/df.default")}"
if [ "$1" = "-P" ]; then
  echo "Filesystem 1024-blocks Used Available Capacity Mounted on"
  echo "mock 99999999 1 $kb 1% $path"
else
  echo "Avail"; [ -e "$DIAG_FX/df.headeronly" ] || echo "$kb"
fi
EOF
    mock mountpoint <<'EOF'
#!/bin/bash
grep -qxF -- "${@: -1}" "$DIAG_FX/mountpoints"
EOF
    mock runuser <<'EOF'
#!/bin/bash
[ -e "$DIAG_FX/pg/hang" ] && exec sleep 600
[ -e "$DIAG_FX/pg/timeout" ] && exit 124
[ -e "$DIAG_FX/pg/fail" ] && { echo "psql: error: connection to server failed" >&2; exit 2; }
cat "$DIAG_FX/pg/databases"
EOF
}

# ---------------------------------------------------------------------------
# Fixture: a healthy container, mutated per test
# ---------------------------------------------------------------------------
set_unit() { printf 'state=%s\nenabled=%s\nrestarts=%s\n' "${2:-active}" "${3:-enabled}" "${4:-0}" > "$FX/units/$1"; }

fx_new() {
    FX="$WORK/fx"; rm -rf -- "${FX:?}"
    mkdir -p "$FX"/{proc/self,proc/1,sys/fs/cgroup,usr/lib/postgresql/16/bin,var/lib/postgresql/16/main} \
             "$FX"/{persistent,var/log,data,srv,var/lib/unifi,var/lib/mongodb,etc/rabbitmq/ssl,sbin,ctl,units,journal,pg}
    printf '0::/\n' > "$FX/proc/self/cgroup"
    echo max > "$FX/sys/fs/cgroup/memory.max"; : > "$FX/sys/fs/cgroup/cgroup.controllers"
    printf 'MemTotal:        8388608 kB\n' > "$FX/proc/meminfo"
    echo systemd > "$FX/proc/1/comm"
    printf '#!/bin/sh\n' > "$FX/usr/lib/postgresql/16/bin/postgres"; chmod +x "$FX/usr/lib/postgresql/16/bin/postgres"
    echo 16 > "$FX/var/lib/postgresql/16/main/PG_VERSION"
    echo 12345678-1234-5234-8234-123456789abc > "$FX/data/uos_uuid"
    echo 5.1.37 > "$FX/usr/lib/version"; echo linux-x64 > "$FX/usr/lib/platform"
    printf '#!/bin/sh\necho board.shortname=UOS-Server\n' > "$FX/sbin/ubnt-tools"; chmod +x "$FX/sbin/ubnt-tools"
    echo 'system_ip=10.0.0.5' > "$FX/var/lib/unifi/system.properties"
    local u
    for u in unifi-core unifi postgresql@16-main mongodb rabbitmq-server nginx systemd-journald; do set_unit "$u"; done
    printf '%s\n' ulp-go ulp-go-syslog uid ucs-agent unifi-directory unifi-identity-update > "$FX/pg/databases"
    : > "$FX/journal/global"
    printf '%s\n' 'tcp LISTEN 0 4096 0.0.0.0:443 0.0.0.0:*' 'tcp LISTEN 0 4096 0.0.0.0:8080 0.0.0.0:*' \
        'tcp LISTEN 0 4096 *:8443 *:*' 'udp UNCONN 0 0 0.0.0.0:3478 0.0.0.0:*' \
        'udp UNCONN 0 0 [::]:10003 [::]:*' > "$FX/ss.out"
    echo 20971520 > "$FX/df.default"; : > "$FX/df.map"
    printf '%s\n' "$FX/persistent" "$FX/var/log" "$FX/data" "$FX/srv" "$FX/var/lib/unifi" \
        "$FX/var/lib/postgresql" "$FX/var/lib/mongodb" "$FX/etc/rabbitmq/ssl" > "$FX/mountpoints"
}

run_diag() {   # run_diag [VAR=value ...]
    env -i PATH="${DIAG_PATHDIR:-$MOCKPATH}" HOME="$WORK" LC_ALL=C.UTF-8 TERM=xterm DIAG_FX="$FX" DIAGNOSTICS_ROOT="$FX" "$@" \
        "$(command -v timeout)" "${DIAG_TIMEOUT:-60}" "$BASH_BIN" "$DUT" ${DIAG_ARGS[@]+"${DIAG_ARGS[@]}"} >"$OUT" 2>&1 </dev/null
    RC=$?
}
run_diag_tty() {  # same, but stdout is a pseudo terminal
    env -i PATH="$MOCKPATH" HOME="$WORK" LC_ALL=C.UTF-8 TERM=xterm DIAG_FX="$FX" DIAGNOSTICS_ROOT="$FX" "$@" \
        "$(command -v timeout)" 60 "$(command -v script)" -qec "$BASH_BIN $DUT" /dev/null >"$OUT" 2>&1 </dev/null
    RC=$?
}
path_without() {  # path_without <tool>: PATH directory holding mocks and tools except <tool>
    local d="$WORK/path-without-$1" f
    rm -rf -- "${d:?}"; mkdir -p "$d"
    for f in "$MOCKDIR"/* "$TOOLDIR"/*; do [ "$(basename "$f")" = "$1" ] || ln -s "$f" "$d/"; done
    printf '%s' "$d"
}
journal_lines() {  # journal_lines <count> <printf template with one %d>
    local i; for ((i=1; i<=$1; i++)); do printf '%s\n' "${2//%d/$i}"; done
}

# ===========================================================================
make_toolbox; make_mocks

# --- Build contract: parser expressions of build.sh must still exist --------
chk "build.sh keeps the summary grep expression" grep -qF "grep -qE 'Failures[[:space:]]*:'" "$BUILD_SH"
chk "build.sh keeps the Failures sed expression" grep -qF "sed -nE 's/.*Failures[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p'" "$BUILD_SH"
chk "build.sh keeps the Warnings sed expression" grep -qF "sed -nE 's/.*Warnings[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p'" "$BUILD_SH"
build_parse() {  # the exact expressions of build.sh against the captured output
    SUM_FAIL="$(sed -nE 's/.*Failures[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p' "$OUT" | head -1)"
    SUM_WARN="$(sed -nE 's/.*Warnings[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p' "$OUT" | head -1)"
    grep -qE 'Failures[[:space:]]*:' "$OUT"
}
parsed_failures() { build_parse && [ "$SUM_FAIL" = "$1" ]; }
parsed() { build_parse && [ "$SUM_FAIL" = "$1" ] && [ "$SUM_WARN" = "$2" ]; }

# --- Exit codes, counters, summary ------------------------------------------
fx_new; run_diag
chk "healthy: exit 0" rc_is 0
chk "healthy: summary counts 0/0" count_is 0 0
chk "healthy: build.sh expressions read 0/0" parsed 0 0
chk "healthy: all-passed line" has "All checks passed."
chk "healthy: every diagnostic section is rendered" bash -c "for s in 'System Resources' 'System' 'UniFi Services' 'Supporting Services' 'PostgreSQL Databases' 'Network Listeners' 'Bind-Mounts & Volume Paths' 'Configuration' 'Recent Errors'; do grep -qF \"▶ \$s\" '$OUT' || exit 1; done"

fx_new; echo 'foo=bar' > "$FX/var/lib/unifi/system.properties"; run_diag
chk "warnings only: exit 1" rc_is 1
chk "warnings only: Failures 0, Warnings 1 (build.sh parse)" parsed 0 1
chk "warnings only: warning wording" has "1 warning(s) — no hard failures."

fx_new; rm "$FX/units/nginx"; run_diag
chk "one failure: exit 1" rc_is 1
chk "one failure: Failures 1, Warnings 0 (build.sh parse)" parsed 1 0
chk "one failure: required unit missing is a FAIL row" has "unit not found — image may be incomplete"

fx_new; rm "$FX/units/nginx" "$FX/var/lib/unifi/system.properties"; set_unit mongodb activating; run_diag
chk "mixed: counters 1 failure, 2 warnings" parsed 1 2
chk "mixed: exit 1" rc_is 1
fx_new; set_unit unifi-mongodb; set_unit mongodb inactive masked; run_diag
chk "unifi-mongodb present and active: MongoDB healthy, masked mongodb ignored" parsed 0 0
fx_new; set_unit unifi-mongodb inactive; run_diag
chk "unifi-mongodb present but inactive: FAIL even when mongodb runs" parsed 1 0

# --- Preflight and optional tools --------------------------------------------
for tool in runuser timeout tail; do
    fx_new; DIAG_PATHDIR="$(path_without "$tool")" run_diag
    chk "missing required tool $tool: exit 2" rc_is 2
    chk "missing required tool $tool: named in message" has "Missing required tools: $tool"
    chk "missing required tool $tool: no summary" lacks "Failures  :"
done
fx_new; DIAG_PATHDIR="$(path_without dpkg)" run_diag
chk "optional dpkg missing: still exit 0" rc_is 0
chk "optional dpkg missing: Architecture falls back to uname" has "$(uname -m)"
fx_new; DIAG_PATHDIR="$(path_without uptime)" run_diag
chk "optional uptime missing: Uptime shows n/a, exit 0" bash -c "grep -qF 'n/a' '$OUT' && [ $RC -eq 0 ]"
fx_new; DIAG_PATHDIR="$(path_without seq)" run_diag
chk "seq is not needed: healthy run without it exits 0" rc_is 0
fx_new; DIAG_PATHDIR="$(path_without hostname)" run_diag
chk "optional hostname missing: still exit 0, no raw error" bash -c "[ $RC -eq 0 ] && ! grep -q 'not found' '$OUT'"
fx_new; DIAG_PATHDIR="$(path_without mktemp)" run_diag  # mktemp stays optional: the journal check degrades
chk "optional mktemp missing: summary still reached" has "Failures  :"
chk "mktemp missing: reported as unavailable journal warning" has "Journal unavailable"

# --- Services -----------------------------------------------------------------
fx_new; set_unit unifi failed enabled; journal_lines 20 'Jan 01 host unifi[1]: line %d' > "$FX/journal/unit-unifi"; run_diag
chk "failed unit: FAIL row, journal excerpt below it" row_then "FAILED" "Last journal entries:"
chk "failed unit: counted as failure" parsed 1 0
fx_new; set_unit unifi active enabled 7; run_diag
chk "active but restarted >=5: warning" has "active but restarted 7x — unstable"
fx_new; set_unit unifi activating; run_diag
chk "activating: warning" has "still starting (activating)"
fx_new; set_unit unifi inactive enabled; run_diag
chk "required unifi inactive+enabled: FAIL (decision 2)" bash -c "grep -qF 'inactive but enabled' '$OUT' && grep -qF 'Failures  : 1' '$OUT'"
fx_new; set_unit ulp-go inactive enabled; run_diag
chk "optional inactive+enabled stays a warning" bash -c "grep -qF 'inactive but enabled' '$OUT' && grep -qF 'Failures  : 0' '$OUT' && grep -qF 'Warnings  : 1' '$OUT'"
fx_new; set_unit unifi-core inactive enabled; run_diag
chk "required unifi-core inactive+enabled: FAIL" parsed 1 0
fx_new; set_unit unifi-core inactive disabled; run_diag
chk "required unifi-core inactive+disabled: FAIL, not INFO" bash -c "grep -qF 'required service is disabled' '$OUT' && ! grep -qF 'inactive (disabled)' '$OUT'"
chk "required unifi-core inactive+disabled: counted as failure" parsed 1 0
fx_new; set_unit unifi inactive disabled; run_diag
chk "required unifi inactive+disabled: FAIL" parsed 1 0
fx_new; set_unit unifi-core activating; run_diag
chk "required unifi-core activating: WARN only" parsed 0 1
fx_new; set_unit ulp-go inactive disabled; run_diag
chk "optional inactive+disabled: INFO row, no counter" bash -c "grep -qF 'inactive (disabled)' '$OUT' && grep -qF 'Warnings  : 0' '$OUT'"
for u in unifi-core unifi postgresql@16-main mongodb rabbitmq-server nginx; do
    for en in enabled disabled; do
        fx_new; set_unit "$u" inactive "$en"; run_diag
        chk "required $u inactive+$en: FAIL counted" parsed_failures 1
    done
    fx_new; set_unit "$u" failed enabled; run_diag
    chk "required $u failed: FAIL counted" parsed_failures 1
    fx_new; set_unit "$u" activating; run_diag
    chk "required $u activating: WARN, no failure" bash -c "grep -qF 'Failures  : 0' '$OUT' && ! grep -qF 'Warnings  : 0' '$OUT'"
done
fx_new; touch "$FX/ctl/fail"; run_diag
chk "dead systemctl: one NOT CHECKABLE row per service section, not one per unit" bash -c "[ \$(grep -cF 'unit states not checked' '$OUT') -eq 2 ]"
fx_new; set_unit nginx 'a|b' enabled; run_diag
chk "supporting unit state containing | keeps its full text" has "state: a|b"
fx_new; set_unit rabbitmq-server failed enabled 0
printf '%s\n' 'Jan 01 host rabbitmq-server[1]: beam.smp crashed' > "$FX/journal/unit-rabbitmq-server"; run_diag
chk "rabbitmq crash signature: Erlang hint shown" has "RabbitMQ/Erlang crash"

# --- PostgreSQL ------------------------------------------------------------------
fx_new; rm -r "${FX:?}/usr/lib/postgresql/16"; run_diag
chk "no PostgreSQL binary: not-determinable warning in services and databases section" parsed 0 2
chk "no PostgreSQL binary: no database rows" lacks "ulp-go-syslog"
add_pg_bin() { mkdir -p "$FX/usr/lib/postgresql/$1/bin"; : > "$FX/usr/lib/postgresql/$1/bin/postgres"; chmod +x "$FX/usr/lib/postgresql/$1/bin/postgres"; }
add_pg_conf() { mkdir -p "$FX/etc/postgresql/$1/main"; : > "$FX/etc/postgresql/$1/main/postgresql.conf"; }
chk "PostgreSQL major selection is identical in entrypoint and diagnostics" bash -c \
    "diff <(sed -n '/^select_pg_major() {\$/,/^}\$/p' '$REPO/docker/uos-entrypoint.sh') <(sed -n '/^select_pg_major() {\$/,/^}\$/p' '$DUT') && grep -q '^select_pg_major() {' '$DUT'"
fx_new; add_pg_bin 14; run_diag
chk "PostgreSQL 14 and 16 installed, existing 16 cluster: 16 is used, healthy" parsed 0 0
fx_new; add_pg_bin 14; rm -r "${FX:?}/var/lib/postgresql/16"; mkdir -p "$FX/var/lib/postgresql/14/main"; echo 14 > "$FX/var/lib/postgresql/14/main/PG_VERSION"
set_unit postgresql@14-main; rm "$FX/units/postgresql@16-main"; run_diag
chk "PostgreSQL 14 and 16 installed, existing 14 cluster: 14 is kept, healthy" parsed 0 0
fx_new; rm -r "${FX:?}/var/lib/postgresql/16"; mkdir -p "$FX/var/lib/postgresql/14/main"; echo 14 > "$FX/var/lib/postgresql/14/main/PG_VERSION"; run_diag
chk "existing 14 cluster but only 16 installed: not determinable, upgrade hint" has "upgrade manually"
fx_new; add_pg_bin 14; rm "$FX/var/lib/postgresql/16/main/PG_VERSION"; add_pg_conf 14; add_pg_conf 16
printf '# comment\n\ndisabled\n' > "$FX/etc/postgresql/14/main/start.conf"; run_diag
chk "PostgreSQL 14 and 16 installed, fresh volume: the auto-start cluster 16 is used" has "${FX}/var/lib/postgresql/16/main/PG_VERSION missing"
fx_new; add_pg_bin 14; rm "$FX/var/lib/postgresql/16/main/PG_VERSION"; run_diag
chk "PostgreSQL 14 and 16 installed, fresh volume, no configured cluster: not determinable (two warnings)" parsed 0 2
fx_new; add_pg_bin 14; rm "$FX/var/lib/postgresql/16/main/PG_VERSION"
mkdir -p "$FX/etc/default/postgresql"; : > "$FX/etc/default/postgresql/14-main"; run_diag
chk "PostgreSQL 14 and 16 installed, fresh volume: the UniFi cluster default 14 is used" has "${FX}/var/lib/postgresql/14/main/PG_VERSION missing"
fx_new; mv "$FX/usr/lib/postgresql/16" "$FX/usr/lib/postgresql/17"; mkdir -p "$FX/var/lib/postgresql/17/main"; echo 17 > "$FX/var/lib/postgresql/17/main/PG_VERSION"
set_unit postgresql@17-main; rm "$FX/units/postgresql@16-main"; run_diag
chk "PostgreSQL major 17 is followed (no fixed 14/16): exit 0" rc_is 0
fx_new; rm "$FX/var/lib/postgresql/16/main/PG_VERSION"; run_diag
chk "uninitialised cluster: FAIL row with hint" row_then "not initialized" "Preseed step may have failed"
fx_new; set_unit postgresql@16-main inactive enabled; run_diag
chk "PostgreSQL not running: database checks skipped with warning" has "PostgreSQL not running — skipped"
fx_new; set_unit uid-agent; sed -i '/^uid$/d' "$FX/pg/databases"; run_diag
chk "hint for a missing database is attached to the MISSING row" row_then "MISSING" "Missing databases cause service failures"
chk "database absent after a successful query: MISSING failure row and hint" bash -c "grep -qF 'MISSING' '$OUT' && grep -qF 'Missing databases cause service failures' '$OUT'"
chk "database absent: exactly one failure" parsed 1 0
fx_new; sed -i '/^uid$/d' "$FX/pg/databases"; run_diag
chk "uid-agent not installed (UniFi OS 6): uid database not required" bash -c "! grep -qF 'MISSING' '$OUT'"
fx_new; touch "$FX/pg/fail"; run_diag
chk "psql error is not reported as MISSING databases" lacks "MISSING"
chk "psql error: NOT CHECKABLE warning with reason, no failure" bash -c "grep -qF 'NOT CHECKABLE — psql query failed (exit status 2)' '$OUT'" 
chk "psql error: counted as warning only" parsed 0 1
fx_new; touch "$FX/pg/timeout"; run_diag
chk "psql timeout is not reported as MISSING databases" lacks "MISSING"
chk "psql timeout: warning only" parsed 0 1
fx_new; touch "$FX/pg/hang"; timed_run DIAGNOSTICS_QUERY_TIMEOUT=1
chk "hanging psql: NOT CHECKABLE after the limit, no MISSING" bash -c "grep -qF 'timed out after 3s' '$OUT' && ! grep -qF MISSING '$OUT'"
chk "hanging psql: counted as warning only" parsed 0 1
chk "hanging psql: run stays short" elapsed_le 15

# --- Listeners ---------------------------------------------------------------------
fx_new; sed -i '/3478/d' "$FX/ss.out"; run_diag
chk "listener missing: FAIL row with hint" row_then "NOT listening — STUN" "Check which service owns this port"
chk "listener missing: one failure" parsed 1 0
fx_new; sed -i 's/0.0.0.0:443 /0.0.0.0:4430 /' "$FX/ss.out"; run_diag
chk "port 4430 does not satisfy 443" has "NOT listening — Web UI"
fx_new; sed -i 's/^udp\(.*\):3478/tcp\1:3478/' "$FX/ss.out"; run_diag
chk "tcp listener does not satisfy udp 3478" has "NOT listening — STUN"
fx_new; sed -i 's/0.0.0.0:443 /127.0.0.1:443 /' "$FX/ss.out"; run_diag
chk "loopback-only listener counts as listening (current behaviour)" lacks "NOT listening — Web UI"
fx_new; sed -i '/:443 /d' "$FX/ss.out"; echo 'tcp LISTEN 0 443 127.0.0.1:9999 0.0.0.0:*' >> "$FX/ss.out"; run_diag
chk "queue column value 443 is not a listener on port 443" has "NOT listening — Web UI"
fx_new; touch "$FX/ss.fail"; run_diag
chk "ss failure: summary still reached" has "Failures  :"
chk "failing ss is not reported as 'NOT listening'" lacks "NOT listening"
chk "failing ss: one NOT CHECKABLE warning, no failure" bash -c "grep -qF 'NOT CHECKABLE — ss failed' '$OUT'" 
chk "failing ss: Failures 0, Warnings 1" parsed 0 1
fx_new; touch "$FX/ss.hang"; timed_run DIAGNOSTICS_QUERY_TIMEOUT=1
chk "hanging ss: NOT CHECKABLE with timeout reason, no failure" bash -c "grep -qF 'NOT CHECKABLE — ss failed (timed out after 1s)' '$OUT'" 
chk "hanging ss: Failures 0" parsed_failures 0

# --- Volumes -----------------------------------------------------------------------
fx_new; rm -r "${FX:?}/srv"; run_diag
chk "volume directory missing: FAIL" has "path does not exist"
fx_new; rm -r "${FX:?}/var/lib/unifi"; sed -i '\#/var/lib/unifi$#d' "$FX/mountpoints"; run_diag
chk "absent /var/lib/unifi (UniFi OS 6): warning row, no failure" bash -c "grep -qF 'directory absent' '$OUT' && ! grep -qF 'path does not exist' '$OUT'"
chk "absent /var/lib/unifi (UniFi OS 6): counted as a warning" parsed_failures 0
fx_new; sed -i '\#/srv$#d' "$FX/mountpoints"; run_diag
chk "volume not a mountpoint: warning with hint" row_then "not bind-mounted" "Add a volume mount"
fx_new; echo "$FX/srv 1048576" > "$FX/df.map"; run_diag
chk "volume below critical floor: CRITICAL failure" has "CRITICAL: 1024 MB free"
fx_new; echo "$FX/srv 5242880" > "$FX/df.map"; run_diag
chk "volume below spec: warning" has "5120 MB free"
fx_new; touch "$FX/df.fail"; run_diag
chk "df failing everywhere: summary still reached" has "Failures  :"
chk "df failing everywhere: not reported as 0 MB free" lacks "CRITICAL: 0 MB"
chk "df failing everywhere: NOT CHECKABLE warnings only (1 disk + 8 volumes)" parsed 0 9
fx_new; touch "$FX/df.headeronly"; run_diag
chk "df returning only a header does not abort the run" has "Failures  :"
chk "df header only: volume rows warn that free space is not determinable" count_is 0 8

# --- Resources and system ---------------------------------------------------------------
fx_new; echo 1073741824 > "$FX/sys/fs/cgroup/memory.max"; run_diag
chk "cgroup limit 1 GB: RAM failure below spec minimum" has "1024 MB (container limit) — below official minimum"
fx_new; echo 2684354560 > "$FX/sys/fs/cgroup/memory.max"; run_diag
chk "cgroup limit 2.5 GB: RAM warning" has "meets spec minimum, OOM-prone under load"
fx_new; echo max > "$FX/sys/fs/cgroup/memory.max"; : > "$FX/proc/meminfo"; run_diag
chk "memory.max=max and unreadable MemTotal: RAM NOT CHECKABLE" has "NOT CHECKABLE — memory size unknown"
chk "memory.max=max and unreadable MemTotal: no RAM OK row" lacks "MB (host total"
fx_new; echo garbage > "$FX/sys/fs/cgroup/memory.max"; run_diag
chk "garbage memory.max: RAM NOT CHECKABLE, run continues" has "NOT CHECKABLE — memory size unknown (memory.max='garbage'"
chk "garbage memory.max: summary still reached" has "Failures  :"
fx_new; echo 4096 > "$FX/df.default"; run_diag
chk "low free disk on data dir: Disk failure" has "4 MB free on"
fx_new; rm "$FX/sys/fs/cgroup/cgroup.controllers"; run_diag
chk "no cgroup v2: warning" has "not detected"
fx_new; echo bash > "$FX/proc/1/comm"; run_diag
chk "PID 1 not systemd: failure" has "bash (systemd expected)"
fx_new; run_diag DIAGNOSTICS_DATA_DIR="$WORK/does-not-exist"
chk "DIAGNOSTICS_DATA_DIR env is honoured (mock df keeps working)" has "free on $WORK/does-not-exist"

# --- Configuration -------------------------------------------------------------------------
fx_new; echo 'not-a-uuid' > "$FX/data/uos_uuid"; run_diag
chk "invalid UUID: failure showing the value" has "invalid format: not-a-uuid"
fx_new; echo 'ver>=1' > "$FX/usr/lib/version"; run_diag
chk "note text '>=' is shown unchanged" has "ver>=1"
fx_new; echo 'aa|bb' > "$FX/data/uos_uuid"; run_diag
chk "message containing | keeps the full note" has "invalid format: aa|bb"
fx_new; rm "$FX/data/uos_uuid"; run_diag
chk "UUID missing: failure with hint" row_then "missing" "Generated on first boot"
fx_new; rm "$FX/usr/lib/version" "$FX/usr/lib/platform"; run_diag
chk "version and platform files missing: two failures" parsed 2 0
fx_new; rm "$FX/sbin/ubnt-tools"; run_diag
chk "ubnt-tools absent: info row only" has "ubnt-tools not present — skipped"
fx_new; printf '#!/bin/sh\necho board.other=x\n' > "$FX/sbin/ubnt-tools"; run_diag
chk "console model unresolved: failure with hint" row_then "unresolved — unifi-core cannot start" "Unsupported console model"
fx_new; printf '#!/bin/sh\necho "ubnt-tools: boom" >&2\nexit 3\n' > "$FX/sbin/ubnt-tools"; run_diag
chk "ubnt-tools exits non-zero with no output: NOT CHECKABLE warning, no failure" bash -c "grep -qF 'NOT CHECKABLE — ubnt-tools id failed (exit status 3)' '$OUT' && ! grep -qF 'unresolved' '$OUT' && grep -qF 'Failures  : 0' '$OUT'"
fx_new; rm "$FX/var/lib/unifi/system.properties"; run_diag
chk "system.properties missing: warning with hint" row_then "system.properties missing" "Devices cannot adopt"
fx_new; : > "$FX/var/lib/unifi/system.properties"; run_diag
chk "system_ip not set: warning" has "not set in system.properties"
fx_new; printf 'system_ip=10.0.0.5\nsystem_ip=10.0.0.6\n' > "$FX/var/lib/unifi/system.properties"; run_diag
chk "duplicate system_ip lines: last value used and flagged" has "10.0.0.6 (key defined multiple times, last value used)"
chk "duplicate system_ip lines: the first value is not shown" lacks "10.0.0.5"
fx_new; { printf 'system_ip='; head -c 3000000 /dev/zero | tr '\0' A; echo; } > "$FX/var/lib/unifi/system.properties"; run_diag
chk "oversized system_ip value is bounded in the output" bash -c "[ \$(wc -c < '$OUT') -lt 100000 ]"
fx_new; printf 'bad\033[31muuid\n' > "$FX/data/uos_uuid"; run_diag
chk "control characters from a bind-mounted file are not printed raw" no_escape
fx_new; echo 'system_ip=not a host!' > "$FX/var/lib/unifi/system.properties"; run_diag
chk "invalid system_ip value: warning, value not echoed" bash -c "grep -qF 'invalid value in system.properties' '$OUT' && ! grep -qF 'not a host' '$OUT'"
fx_new; head -c 1000000 /dev/zero | tr '\0' x > "$FX/data/uos_uuid"; run_diag
chk "oversized UUID file: bounded read, invalid-format failure" bash -c "grep -qF 'invalid format:' '$OUT' && [ \$(wc -c < '$OUT') -lt 20000 ]"

# --- Journal analysis ---------------------------------------------------------------------
fx_new; printf '%s\n' '2026-01-01T00:00:00+0000 host kernel: something broke' > "$FX/journal/global"; run_diag
chk "one journal error: warning, exit 1" bash -c "grep -qF '1 error-level entries' '$OUT' && [ $RC -eq 1 ]"
fx_new; printf '%s\n' '2026-01-01T00:00:00+0000 host smartd[1]: noise' '-- Journal begins' > "$FX/journal/global"; run_diag
chk "known noise lines are filtered out" has "No unexpected error-level journal entries"
for n in 'unifi[1]: user: unifi' 'unifi[1]: data: x' 'unifi[1]: tmpfs: x' 'unifi[1]: Warning: Could not mount tmpfs' \
         'unifi[1]: Skipping load-environment' 'unifi[1]: init-uos complete' \
         'pre-start[1]: createuser: error: creation of new role failed: ERROR:  role "unifi-core" already exists'; do
    fx_new; printf '%s\n' "2026-01-01T00:00:00+0000 host $n" > "$FX/journal/global"; run_diag
    chk "noise pattern is filtered: $n" has "No unexpected error-level journal entries"
done
fx_new; printf '%s\n' '2026-01-01T00:00:00+0000 host unifi[1]: real failure' > "$FX/journal/global"; run_diag
chk "a non-noise unifi line is kept" has "1 error-level entries"
fx_new; rm "$FX/units/systemd-journald"; run_diag
chk "journald not running: warning and summary reached" bash -c "grep -qF 'journald not running' '$OUT' && grep -qF 'Warnings  : 1' '$OUT'"
fx_new; touch "$FX/journal/global-fail"; run_diag
chk "journalctl fails: reason shown, summary reached" bash -c "grep -qF 'Journal unavailable — error status unknown (Failed to open journal' '$OUT' && grep -qF 'Failures  :' '$OUT'"
fx_new; journal_lines 80 '2026-01-01T00:00:00+0000 host app[1]: failure number %d' > "$FX/journal/global"; run_diag
chk "more than 50 entries: 50 shown plus an exact total" has "… 80 total."
fx_new; journal_lines 30 '2026-01-01T00:00:00+0000 host app[1]: failure number %d' > "$FX/journal/global"; run_diag DIAGNOSTICS_JOURNAL_MAX_LINES=30
chk "reading capped at the limit: 'at least N' wording, no total" bash -c "grep -qF 'at least 30 (journal read capped at 30 lines)' '$OUT' && ! grep -qF ' total.' '$OUT'"
fx_new; { journal_lines 55 '2026-01-01T00:00:00+0000 host app[1]: failure number %d'; journal_lines 5 '2026-01-01T00:00:00+0000 host smartd[1]: noise %d'; } > "$FX/journal/global"; run_diag DIAGNOSTICS_JOURNAL_MAX_LINES=60
chk "capped read with filtered noise does not claim a total" lacks " total."
fx_new; printf '%s\n' '2026-01-01T00:00:00+0000 host systemd[1]: unifi.service: Scheduled restart job, restart counter is at 7.' > "$FX/journal/global"; run_diag
chk "restart-counter line: crash-loop hint with counter" has "has restarted 7x"
chk "crash-loop hint names the unit, not systemd" has "Crash loop: unifi.service has restarted 7x"
fx_new; { echo '2026-01-01T00:00:00+0000 host k[1]: Out of memory: Killed process 5 (x)'; journal_lines 6000 '2026-01-01T00:00:00+0000 host filler[1]: error line %d with padding to make the block large enough .................'; } > "$FX/journal/global"
run_diag DIAGNOSTICS_JOURNAL_MAX_LINES=100000
chk "OOM hint survives a large journal block (grep -q under pipefail)" has "OOM kill detected"
fx_new; printf '%s\n' '2026-01-01T00:00:00+0000 host k[1]: Out of memory: Killed process 5 (x)' > "$FX/journal/global"; run_diag
chk "OOM hint shown for a small journal block" has "OOM kill detected"
fx_new; { echo '2026-01-01T00:00:00+0000 host systemd[1]: a*.service: Scheduled restart job, restart counter is at 6.'
          echo '2026-01-01T00:00:00+0000 host systemd[1]: unifi.service: Scheduled restart job, restart counter is at 9.'; } > "$FX/journal/global"
touch "$FX/a.service" "$FX/unifi.service"; run_diag
chk "crash loop: each unit named literally with its own counter, no glob expansion" bash -c "grep -qF 'Crash loop: a*.service has restarted 6x' '$OUT' && grep -qF 'Crash loop: unifi.service has restarted 9x' '$OUT'"

# --- Output modes -------------------------------------------------------------------------------
fx_new; run_diag
chk "no TTY: no ANSI escape sequences" no_escape
fx_new; run_diag FORCE_COLOR=1
chk "FORCE_COLOR=1 without TTY: colours are emitted" has_escape
fx_new; run_diag_tty
chk "TTY: colours are emitted" has_escape
fx_new; run_diag_tty NO_COLOR=1
chk "NO_COLOR=1 on a TTY disables colours" no_escape
fx_new; run_diag_tty TERM=dumb
chk "TERM=dumb on a TTY disables colours" no_escape
fx_new; run_diag_tty NO_COLOR=1 FORCE_COLOR=1
chk "NO_COLOR takes priority over FORCE_COLOR" no_escape
fx_new; run_diag NO_COLOR=1 FORCE_COLOR=1
chk "NO_COLOR takes priority over FORCE_COLOR without a TTY" no_escape
fx_new; run_diag FORCE_COLOR=1 TERM=dumb
chk "FORCE_COLOR=1 overrides TERM=dumb" has_escape
fx_new; run_diag_tty NO_COLOR=
chk "empty NO_COLOR does not disable colours" has_escape

# --- Arguments and path override ------------------------------------------------------------------
fx_new; DIAG_ARGS=(--help); run_diag; DIAG_ARGS=()
chk "--help: exit 0, usage with colour priority, no checks run" bash -c "[ $RC -eq 0 ] && grep -qF 'NO_COLOR' '$OUT' && grep -qF 'DIAGNOSTICS_ROOT' '$OUT' && ! grep -qF 'Failures  :' '$OUT'"
fx_new; DIAG_ARGS=(-h); run_diag; DIAG_ARGS=()
chk "-h behaves like --help" rc_is 0
fx_new; DIAG_ARGS=(--bogus); run_diag; DIAG_ARGS=()
chk "unknown argument: exit 64, message and usage, no checks run" bash -c "[ $RC -eq 64 ] && grep -qF 'unknown argument: --bogus' '$OUT' && grep -qF 'usage: diagnostics' '$OUT' && ! grep -qF 'Failures  :' '$OUT'"
fx_new; DIAG_ARGS=("$(printf 'a\033[31mb')"); run_diag; DIAG_ARGS=()
chk "unknown argument with control characters is printed sanitised" no_escape
fx_new; run_diag DIAGNOSTICS_ROOT=relative/path
chk "DIAGNOSTICS_ROOT relative: rejected with a warning naming the variable" has "invalid value (expected an absolute path"
chk "DIAGNOSTICS_ROOT invalid: summary still reached" has "Failures  :"

# --- Environment validation (F7) --------------------------------------------------------------------
for v in DIAGNOSTICS_WARN_RAM_MB DIAGNOSTICS_CRIT_DISK_MB DIAGNOSTICS_JOURNAL_MAX_LINES; do
    fx_new; run_diag "$v=abc"
    chk "$v=abc: summary still reached" has "Failures  :"
    chk "$v=abc: rejected with a message naming the variable, no raw bash error" \
        bash -c "! grep -q 'integer expression expected\|syntax error' '$OUT' && grep -qF '$v' '$OUT'"
    chk "$v=abc: one warning row naming the default, no failure" bash -c "grep -qF 'using default' '$OUT' && grep -qF 'Failures  : 0' '$OUT' && grep -qF 'Warnings  : 1' '$OUT'"
done
fx_new; run_diag DIAGNOSTICS_QUERY_TIMEOUT=0
chk "out-of-range value is rejected like a malformed one" bash -c "grep -qF 'DIAGNOSTICS_QUERY_TIMEOUT' '$OUT' && grep -qF 'using default 5' '$OUT'"
fx_new; run_diag DIAGNOSTICS_CRIT_DISK_MB=08 DIAGNOSTICS_JOURNAL_MAX_LINES=0100
chk "leading zeros are decimal, not an octal error" bash -c "grep -qF 'Warnings  : 0' '$OUT' && ! grep -q 'value too great' '$OUT'"
fx_new; run_diag DIAGNOSTICS_DATA_DIR=relative/path
chk "DIAGNOSTICS_DATA_DIR relative: warning and default used" bash -c "grep -qF 'DIAGNOSTICS_DATA_DIR' '$OUT' && grep -qF 'free on $FX/var/lib' '$OUT' && grep -qF 'Failures  : 0' '$OUT'"
fx_new; run_diag DIAGNOSTICS_DATA_DIR=$'/tmp/a\nb'
chk "DIAGNOSTICS_DATA_DIR with a newline is rejected" bash -c "grep -qF 'DIAGNOSTICS_DATA_DIR' '$OUT' && grep -qF 'Warnings  : 1' '$OUT'"

# --- Unusual system states ------------------------------------------------------------------------------
fx_new; touch "$FX/ctl/fail" "$FX/ss.fail" "$FX/df.fail" "$FX/journal/global-fail" "$FX/pg/fail"; rm "$FX/proc/meminfo"; run_diag
chk "everything broken: summary reached, exit 1" bash -c "grep -qF 'Failures  :' '$OUT' && [ $RC -eq 1 ]"
fx_new; touch "$FX/ctl/fail"; run_diag
chk "systemctl unreachable: summary reached" has "Failures  :"
chk "unreachable systemctl is not reported as 'unit not found'" lacks "unit not found"
chk "unreachable systemctl: NOT CHECKABLE warnings, Failures 0" bash -c "grep -qF 'NOT CHECKABLE — systemctl cannot reach systemd' '$OUT' && grep -qF 'Failures  : 0' '$OUT' && ! grep -qF 'Warnings  : 0' '$OUT'"
fx_new; touch "$FX/ctl/hang"; DIAG_TIMEOUT=10 timed_run DIAGNOSTICS_QUERY_TIMEOUT=1
chk "hanging systemctl does not hang the tool" fast_enough
chk "hanging systemctl: summary reached, Failures 0, NOT CHECKABLE with timeout reason" bash -c "grep -qF 'systemctl timed out after 1s' '$OUT' && grep -qF 'Failures  : 0' '$OUT'"
chk "hanging systemctl: one probe only, not one timeout per unit" elapsed_le 5
fx_new; touch "$FX/journal/hang"; timed_run DIAGNOSTICS_QUERY_TIMEOUT=1
chk "hanging journalctl: reported as NOT CHECKABLE, summary reached" bash -c "grep -qF 'NOT CHECKABLE: journalctl timed out after 3s' '$OUT' && grep -qF 'Failures  : 0' '$OUT'"
fx_new; touch "$FX/ss.hang"; DIAG_TIMEOUT=20 timed_run DIAGNOSTICS_QUERY_TIMEOUT=3 DIAGNOSTICS_TIME_BUDGET=3
chk "exhausted time budget: later checks are NOT CHECKABLE, not failures" bash -c "grep -qF 'time budget of 3s exhausted' '$OUT' && grep -qF 'Failures  : 0' '$OUT'"
chk "exhausted time budget: total run bounded by the budget" elapsed_le 8
fx_new; set_unit rabbitmq-server failed enabled
printf '%s\n' 'Jan 01 host rabbitmq-server[1]: beam.smp crashed' > "$FX/journal/unit-rabbitmq-server"; run_diag
chk "RabbitMQ crash signature gives no rm -rf recommendation" lacks "rm -rf"
chk "RabbitMQ crash signature: hint says to read the concrete error first" has "Read the concrete RabbitMQ error"

# ---------------------------------------------------------------------------
printf '\nResults: %d passed, %d failed, %d expected failures (XFAIL), %d unexpected passes (XPASS)\n' \
    "$N_PASS" "$N_FAIL" "$N_XFAIL" "$N_XPASS"
if [ "${#XFAIL_LIST[@]}" -gt 0 ]; then
    printf 'Expected failures (target behaviour not implemented yet):\n'
    printf '  - %s\n' "${XFAIL_LIST[@]}"
fi
[ "$N_FAIL" -eq 0 ] && [ "$N_XPASS" -eq 0 ]
