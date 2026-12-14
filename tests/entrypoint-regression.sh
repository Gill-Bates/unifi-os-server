#!/usr/bin/env bash
#
# tests/entrypoint-regression.sh
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

# Regression suite: PostgreSQL/MongoDB data safety of docker/uos-entrypoint.sh and the legacy guard.
# The read-only cluster listing is extracted from the entrypoint and run against fixture roots.
set -uo pipefail
REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ENTRY="$REPO/docker/uos-entrypoint.sh"
GUARD="$REPO/docker/uos-legacy-guard.sh"
VERBOSE=0
[ "${1:-}" = "-v" ] && VERBOSE=1
WORK="$(mktemp -d "${TMPDIR:-/tmp}/entrypoint-regression.XXXXXX")" || exit 1
trap 'rm -rf -- "${WORK:?}"' EXIT
N_PASS=0; N_FAIL=0

chk() {
    local desc="$1"; shift
    if "$@"; then N_PASS=$((N_PASS+1)); [ "$VERBOSE" -eq 1 ] && printf 'PASS   %s\n' "$desc"
    else N_FAIL=$((N_FAIL+1)); printf 'FAIL   %s\n' "$desc"; fi
}

extract() { sed -n "/^$1() {\$/,/^}\$/p" "$ENTRY"; }
[ -n "$(extract list_pg_clusters)" ] || { printf 'FAIL   function list_pg_clusters missing in entrypoint\n'; exit 1; }
eval "$(extract list_pg_clusters)"

# Code lines only: comments may name the removed tools.
CODE="$(grep -vE '^[[:space:]]*#' "$ENTRY")"
no_code() { ! grep -Eqi "$1" <<< "$CODE"; }

# --- the entrypoint contains no PostgreSQL write path ---------------------------------
chk "no initdb, createdb, createuser, dropdb or dropuser" no_code '\b(initdb|createdb|createuser|dropdb|dropuser)\b'
chk "no psql, pg_ctl or pg_isready" no_code '\b(psql|pg_ctl|pg_isready)\b'
chk "no DROP, CREATE USER or GRANT statement" no_code '\b(drop (database|role|user|table)|create (user|role|database)|grant all)\b'
chk "no preseed function, marker or database list" no_code 'preseed|db_configs|select_pg_major|select_pg_cluster|find_pg_preseed_marker|pg_instance_conn'
chk "no write to the PostgreSQL or MongoDB data trees" no_code '\b(chown|chmod|mkdir|touch|rm|mv|cp)\b[^|;&]*(/var/lib/postgresql|/data/postgresql|/var/lib/mongodb|/data/unifi/data)'
chk "the entrypoint parses" bash -n "$ENTRY"

# --- cluster listing is read-only on a simulated 5.x and a fresh 6.0.24 layout -----------
# Hash content, owner, group and mode, so a chown or chmod on the tree is caught too.
tree_hash() { (cd "$1" && find . -print0 | sort -z | xargs -0 -r sh -c 'for f; do if [ -f "$f" ]; then c="$(md5sum < "$f")"; else c=-; fi; printf "%s %s %s %s\n" "$f" "$(stat -c "%U:%G %a" "$f")" "$c" "$(stat -c "%u:%g" "$f")"; done' _ | md5sum); }
fx() {
    FX="$WORK/$1"; rm -rf "$FX"; mkdir -p "$FX/usr/lib/postgresql/14/bin" "$FX/etc/default/postgresql"
    : > "$FX/usr/lib/postgresql/14/bin/postgres"; chmod +x "$FX/usr/lib/postgresql/14/bin/postgres"
}
cluster_data() { mkdir -p "$FX/var/lib/postgresql/14/$1"; echo 14 > "$FX/var/lib/postgresql/14/$1/PG_VERSION"; echo "role+db payload $1" > "$FX/var/lib/postgresql/14/$1/base-marker"; }
list_is() { [ "$(list_pg_clusters "$FX" 14 | tr '\n' ' ')" = "$1 " ]; }

fx five; cluster_data main; mkdir -p "$FX/var/lib/mongodb"; echo "mongo payload" > "$FX/var/lib/mongodb/WiredTiger"
# A legacy tree owned by another user: a recursive chown would change it (needs root to set up).
if [ "$(id -u)" -eq 0 ]; then chown -R 12345:12345 "$FX/var/lib/mongodb"; fi
chmod 700 "$FX/var/lib/mongodb"
BEFORE="$(tree_hash "$FX")"
chk "5.x layout: the existing cluster is listed" list_is main
list_pg_clusters "$FX" 14 >/dev/null
chk "5.x layout: listing leaves PostgreSQL and MongoDB data byte-for-byte untouched" test "$BEFORE" = "$(tree_hash "$FX")"

# Fresh 6.0.24 (run 48336350407): apps and main run under /data/postgresql, nothing under /var/lib.
fx six; mkdir -p "$FX/data/postgresql/14/apps/data" "$FX/data/postgresql/14/main/data" "$FX/data/unifi/data/db" "$FX/etc/systemd/system/multi-user.target.wants"
ln -s /lib/systemd/system/postgresql@.service "$FX/etc/systemd/system/multi-user.target.wants/postgresql@14-apps.service"
ln -s /lib/systemd/system/postgresql@.service "$FX/etc/systemd/system/multi-user.target.wants/postgresql@14-main.service"
BEFORE="$(tree_hash "$FX")"
chk "fresh 6.0.24 layout: both instances are listed, no cluster is chosen or created" list_is "apps main"
list_pg_clusters "$FX" 14 >/dev/null
chk "fresh 6.0.24 layout: listing leaves the tree untouched" test "$BEFORE" = "$(tree_hash "$FX")"
chk "fresh 6.0.24 layout: no PostgreSQL data appears under /var/lib/postgresql" test ! -e "$FX/var/lib/postgresql"
fx bad; : > "$FX/etc/default/postgresql/14-bad;name"; : > "$FX/etc/default/postgresql/14-apps"
chk "unsafe cluster name is ignored" list_is apps

# --- Synology overrides write only systemd drop-ins -------------------------------------
SYN="$(sed -n '/^# Apply Synology patches/,/^# Set UOS_SYSTEM_IP/p' "$ENTRY")"
chk "Synology block writes only systemd drop-ins for PostgreSQL" bash -c '! grep -E "postgresql" <<< "$1" | grep -vE "systemd/system/postgresql@|/usr/lib/postgresql|list_pg_clusters|pg_|PG_|# " | grep -q .' _ "$SYN"

# --- RabbitMQ compatibility drop-in is opt-in and removes only owned generated files -----
eval "$(extract file_has_exact_content)"
eval "$(extract remove_generated_file_if_exact)"
eval "$(extract write_file_atomically)"
eval "$(extract configure_rabbitmq_legacy_startup)"
eval "$(extract is_synology_platform)"
eval "$(extract update_system_ip_property)"
eval "$(extract is_valid_system_ip)"
RABBIT_FIX="$WORK/rabbitmq"
mkdir -p "$RABBIT_FIX"
printf '[Service]\nExecStartPost=/vendor/policy\n' > "$RABBIT_FIX/high-tier-tuning.conf"
printf '[Service]\nType=simple\n' > "$RABBIT_FIX/override.conf"
log_warn() { WARNED="$*"; }
configure_rabbitmq_legacy_startup synology "$RABBIT_FIX"
chk "Synology mode removes the exact legacy override" test ! -e "$RABBIT_FIX/override.conf"

printf '[Service]\nType=simple\n' > "$RABBIT_FIX/override.conf"
configure_rabbitmq_legacy_startup "" "$RABBIT_FIX"
chk "non-Synology start keeps an identical manual override" test -f "$RABBIT_FIX/override.conf"
WARNED=""
configure_rabbitmq_legacy_startup unraid "$RABBIT_FIX"
chk "unknown HARDWARE_PLATFORM warns with value and valid values" bash -c '[[ "$1" == *unraid*synology-legacy* ]]' _ "$WARNED"
rm -f "$RABBIT_FIX/override.conf"

printf '[Service]\nType=simple\n# administrator change\n' > "$RABBIT_FIX/override.conf"
configure_rabbitmq_legacy_startup synology "$RABBIT_FIX"
chk "administrator-modified RabbitMQ override is preserved" grep -Fq '# administrator change' "$RABBIT_FIX/override.conf"

rm -f "$RABBIT_FIX/override.conf"
printf '[Service]\nType=simple\n' > "$WORK/rabbitmq-target"
ln -s "$WORK/rabbitmq-target" "$RABBIT_FIX/override.conf"
configure_rabbitmq_legacy_startup synology "$RABBIT_FIX"
chk "symlinked RabbitMQ override is preserved" test -L "$RABBIT_FIX/override.conf"

rm -f "$RABBIT_FIX/override.conf"
configure_rabbitmq_legacy_startup synology-legacy "$RABBIT_FIX"
chk "compatibility mode writes an early RabbitMQ drop-in" test -f "$RABBIT_FIX/00-uos-rabbitmq-legacy.conf"
chk "compatibility mode selects Type=simple" grep -Fxq 'Type=simple' "$RABBIT_FIX/00-uos-rabbitmq-legacy.conf"
chk "compatibility readiness uses a bounded broker startup check" grep -Eq '^ExecStartPost=/usr/bin/timeout .* 120s /usr/sbin/rabbitmqctl wait --pid \$MAINPID --timeout 115$' "$RABBIT_FIX/00-uos-rabbitmq-legacy.conf"
chk "compatibility drop-in does not reset vendor ExecStartPost policies" bash -c '! grep -Fxq "ExecStartPost=" "$1"' _ "$RABBIT_FIX/00-uos-rabbitmq-legacy.conf"
chk "compatibility setup preserves vendor policy drop-ins" grep -Fxq 'ExecStartPost=/vendor/policy' "$RABBIT_FIX/high-tier-tuning.conf"
chk "compatibility write leaves no temp file behind" bash -c '! ls -A "$1" | grep -vxE "00-uos-rabbitmq-legacy.conf|high-tier-tuning.conf"' _ "$RABBIT_FIX"
configure_rabbitmq_legacy_startup synology "$RABBIT_FIX"
chk "opt-out removes the exact compatibility drop-in" test ! -e "$RABBIT_FIX/00-uos-rabbitmq-legacy.conf"

RABBIT_INTERRUPTED="$WORK/rabbitmq-interrupted"
mkdir -p "$RABBIT_INTERRUPTED"
interrupted_write_leaves_nothing() { ( mv() { return 1; }; ! write_file_atomically "$RABBIT_INTERRUPTED/x.conf" data ) && test -z "$(ls -A "$RABBIT_INTERRUPTED")"; }
chk "failed publish leaves neither a final nor a temp file" interrupted_write_leaves_nothing

RABBIT_COLLISION="$WORK/rabbitmq-collision"
mkdir -p "$RABBIT_COLLISION"
printf '[Service]\n# administrator-owned\n' > "$RABBIT_COLLISION/00-uos-rabbitmq-legacy.conf"
log_error() { :; }
compatibility_write_refuses_collision() { ! configure_rabbitmq_legacy_startup synology-legacy "$RABBIT_COLLISION"; }
chk "compatibility mode refuses to overwrite a non-generated drop-in" compatibility_write_refuses_collision
chk "compatibility mode preserves a non-generated drop-in" grep -Fq '# administrator-owned' "$RABBIT_COLLISION/00-uos-rabbitmq-legacy.conf"

rm -rf "$RABBIT_COLLISION/00-uos-rabbitmq-legacy.conf"
printf '[Service]\n# symlink target\n' > "$WORK/rabbitmq-collision-target"
ln -s "$WORK/rabbitmq-collision-target" "$RABBIT_COLLISION/00-uos-rabbitmq-legacy.conf"
chk "compatibility mode refuses to overwrite a drop-in symlink" compatibility_write_refuses_collision
chk "compatibility mode preserves a drop-in symlink" test -L "$RABBIT_COLLISION/00-uos-rabbitmq-legacy.conf"

chk "Synology platform selector accepts the default patched mode" is_synology_platform synology
chk "Synology platform selector accepts the explicit legacy mode" is_synology_platform synology-legacy
unknown_platform_is_rejected() { ! is_synology_platform unknown; }
chk "Synology platform selector rejects unrelated values" unknown_platform_is_rejected
plain_synology_uses_vendor_startup() { configure_rabbitmq_legacy_startup synology "$RABBIT_FIX" && test ! -e "$RABBIT_FIX/00-uos-rabbitmq-legacy.conf"; }
unset_platform_uses_vendor_startup() { configure_rabbitmq_legacy_startup "" "$RABBIT_FIX" && test ! -e "$RABBIT_FIX/00-uos-rabbitmq-legacy.conf"; }
chk "plain Synology keeps vendor RabbitMQ startup" plain_synology_uses_vendor_startup
chk "unset platform keeps vendor RabbitMQ startup" unset_platform_uses_vendor_startup
chk "Compose documents both Synology platform values" grep -Fq 'synology-legacy' "$REPO/docker-compose.yaml"

# --- legacy-data guard: static contract --------------------------------------------------
GUARD_CODE="$(grep -vE '^[[:space:]]*#' "$GUARD")"
guard_no_code() { ! grep -Eq "$1" <<< "$GUARD_CODE"; }
chk "the guard parses" bash -n "$GUARD"
chk "guard: no write to the PostgreSQL or MongoDB data trees" guard_no_code '\b(chown|chmod|mkdir|touch|rm|mv|cp)\b[^|;&]*(/var/lib/postgresql|/data/postgresql|/var/lib/mongodb|/data/unifi/data)'
chk "guard: no writer command and no sleep" guard_no_code '(^|[^[:alnum:]_-])(chown|chmod|mkdir|touch|rm|mv|cp|tee|ln|install|sleep|dd|truncate|rsync)([^[:alnum:]_-]|$)'
guard_no_redirect() { ! grep -Pq '(?<![-=])>(?!&2\b|\s*/dev/null)' <<< "$GUARD_CODE"; }
chk "guard: no redirect except to /dev/null or stderr" guard_no_redirect
chk "guard: sets no shell options" guard_no_code '(^|[;&[:space:]])set -[-A-Za-z]*[eEuo]'
ENTRY_LINES="$(grep -nvE '^[[:space:]]*#' "$ENTRY")"
line_of() { grep -m1 -E "$1" <<< "$ENTRY_LINES" | cut -d: -f1; }
GUARD_LINE="$(line_of '^[0-9]+:uos_legacy_guard ""')"
before_guard() { local l; l="$(line_of "$1")"; [ -n "$GUARD_LINE" ] && [ -n "$l" ] && [ "$GUARD_LINE" -lt "$l" ]; }
chk "entrypoint: the guard runs before the uuid write" before_guard '^[0-9]+:[[:space:]]*write_uos_uuid "'
chk "entrypoint: the guard runs before /usr/lib/version is written" before_guard '> /usr/lib/version'
chk "entrypoint: the guard runs before ensure_dir calls" before_guard '^[0-9]+:ensure_dir '
chk "entrypoint: the guard runs before systemd is started" before_guard '^[0-9]+:exec /sbin/init'
chk "entrypoint: a refusal exits" grep -Eq '^uos_legacy_guard "" \|\| exit "\$\?"$' "$ENTRY"
chk "Dockerfile.runtime copies the guard to the sourced path" grep -Eq '^COPY .*docker/uos-legacy-guard\.sh /usr/local/lib/uos/legacy-guard\.sh$' "$REPO/docker/Dockerfile.runtime"
chk "entrypoint sources the path the Dockerfile installs" grep -Fq '. /usr/local/lib/uos/legacy-guard.sh' "$ENTRY"
chk "guard points to the full 5.x upgrade procedure in docs/README.md" grep -Fq "github.com/Gill-Bates/unifi-os-server/blob/main/docs/README.md#upgrading-from-5x-to-6x" "$GUARD"
chk ".dockerignore un-ignores the guard" grep -Fxq '!docker/uos-legacy-guard.sh' "$REPO/.dockerignore"
# --- legacy-data guard: v5 data blocks startup; fresh and v6 data start -----------------
log_error() { printf 'ERROR %s\n' "$*" >&2; }; log_warn() { printf 'WARN %s\n' "$*" >&2; }; log_info() { printf 'INFO %s\n' "$*"; }
# shellcheck source=docker/uos-legacy-guard.sh
. "$GUARD"
# gfx <name>: fixture root with legacy mounts and the current v6 data layout.
gfx() { FX="$WORK/g-$1"; rm -rf "$FX"; mkdir -p "$FX/var/lib/mongodb" "$FX/var/lib/postgresql" "$FX/data/unifi/data/db" "$FX/data/postgresql/14/main/data"; }
g_mongo() { echo wt > "$FX/var/lib/mongodb/WiredTiger"; : > "$FX/var/lib/mongodb/collection-0--1.wt"; }
g_pg_legacy() { mkdir -p "$FX/var/lib/postgresql/14/main"; echo 14 > "$FX/var/lib/postgresql/14/main/PG_VERSION"; }
g_v6() { echo wt > "$FX/data/unifi/data/db/WiredTiger"; echo 14 > "$FX/data/postgresql/14/main/data/PG_VERSION"; }
G_RC=0; G_OUT=
guard_run() { G_OUT="$(uos_legacy_guard "$FX" 2>&1)"; G_RC=$?; }
out_has() { grep -Fq -- "$1" <<< "$G_OUT"; }
expect() {
    local desc="$1" rc="$2" t before; shift 2
    before="$(tree_hash "$FX")"; guard_run
    chk "$desc: returns $rc" test "$G_RC" -eq "$rc"
    for t in "$@"; do chk "$desc: output has '$t'" out_has "$t"; done
    chk "$desc: the tree is byte-for-byte untouched" test "$before" = "$(tree_hash "$FX")"
}

chk "guard parses" bash -n "$GUARD"
chk "guard: no writer command or sleep" guard_no_code '(^|[^[:alnum:]_-])(chown|chmod|mkdir|touch|rm|mv|cp|tee|ln|install|sleep|dd|truncate|rsync)([^[:alnum:]_-]|$)'
chk "guard: no migration flags or marker state" guard_no_code 'UOS_MIGRATE_LEGACY|UOS_IGNORE_LEGACY|MARKER|STAGING|MIGRATION_AVAILABLE'

gfx fresh; expect "fresh install with empty legacy mounts" 0; chk "fresh install: no log output" test -z "$G_OUT"
gfx current; g_v6; expect "existing v6 MongoDB and PostgreSQL data" 0; chk "existing v6: no log output" test -z "$G_OUT"
gfx mongo; g_mongo; g_v6
log_section() { printf 'SECTION %s\n' "$*"; }
expect "v5 MongoDB plus populated v6 target refuses" 69 "Existing mongodb data: /var/lib/mongodb" "No data was changed" "Network .unf backup" "autobackup_*.unf" "without the 5.x image" "Network Settings, then Control Plane, then Backups" "full OS backup (.unifi)" "Option 1 (recommended)" "Option 2 (manual, unsupported, no warranty)" "/var/lib/mongodb -> /data/unifi/data/db"
chk "refusal prints the Legacy data section header" grep -Fq 'SECTION Legacy data' <<< "$G_OUT"
unset -f log_section
# Previously shipped bypass values cannot cause startup to continue.
BEFORE="$(tree_hash "$FX")"; G_OUT="$(UOS_IGNORE_LEGACY=true UOS_MIGRATE_LEGACY=true uos_legacy_guard "$FX" 2>&1)"; G_RC=$?
chk "legacy flags do not bypass the refusal" test "$G_RC" -eq 69
chk "legacy flags still leave all data untouched" test "$BEFORE" = "$(tree_hash "$FX")"
gfx pg; g_pg_legacy
expect "v5 PostgreSQL cluster refuses" 69 "Existing postgresql data: /var/lib/postgresql/14/main" "Option 2 (manual, unsupported, no warranty)" "/var/lib/postgresql/14/main -> /data/postgresql/14/main/data"
gfx both; g_mongo; g_pg_legacy; g_v6
expect "both v5 database paths refuse together" 69 "/var/lib/mongodb" "/var/lib/postgresql/14/main"
gfx files-only; : > "$FX/var/lib/mongodb/mongod.lock"; expect "MongoDB lock alone is not legacy database data" 0
gfx mongo-wt; : > "$FX/var/lib/mongodb/collection-9.wt"; expect "a WiredTiger data file identifies the old MongoDB path" 69 "Existing mongodb data"
gfx mongo-alias; g_v6; rm -rf "$FX/var/lib/mongodb"; ln -s ../../data/unifi/data/db "$FX/var/lib/mongodb"
expect "same MongoDB tree through a symlink is allowed" 0
chk "same-tree MongoDB alias: no finding" test -z "$(uos_legacy_findings "$FX")"
gfx pg-alias; g_v6; rm -rf "$FX/var/lib/postgresql"; mkdir -p "$FX/var/lib/postgresql/14"; ln -s "$FX/data/postgresql/14/main/data" "$FX/var/lib/postgresql/14/main"
expect "same PostgreSQL tree through a symlink is allowed" 0
chk "same-tree PostgreSQL alias: no finding" test -z "$(uos_legacy_findings "$FX")"
gfx pg-external-link; mkdir -p "$WORK/old-pg/14/main"; echo 14 > "$WORK/old-pg/14/main/PG_VERSION"; rm -rf "$FX/var/lib/postgresql"; ln -s "$WORK/old-pg" "$FX/var/lib/postgresql"
expect "separate legacy PostgreSQL data through a symlink still refuses" 69 "/var/lib/postgresql/14/main"
gfx pg-broken-link; rm -rf "$FX/var/lib/postgresql"; ln -s "$WORK/missing-pg" "$FX/var/lib/postgresql"
expect "unresolvable PostgreSQL mount path refuses startup" 69 "cannot inspect /var/lib/postgresql"
gfx mongo-external-link; mkdir -p "$WORK/old-mongo"; echo wt > "$WORK/old-mongo/WiredTiger"; rm -rf "$FX/var/lib/mongodb"; ln -s "$WORK/old-mongo" "$FX/var/lib/mongodb"
expect "separate legacy MongoDB data through a symlink still refuses" 69 "Existing mongodb data"
# A failed directory enumeration must refuse; the test stub makes the filesystem error deterministic even as root.
gfx unreadable; mkdir -p "$WORK/find-failure"; cat > "$WORK/find-failure/find" <<'FIND_STUB'
#!/usr/bin/env bash
exit 1
FIND_STUB
chmod +x "$WORK/find-failure/find"
BEFORE="$(tree_hash "$FX")"; G_OUT="$(PATH="$WORK/find-failure:$PATH" uos_legacy_guard "$FX" 2>&1)"; G_RC=$?
chk "unreadable PostgreSQL enumeration refuses startup" test "$G_RC" -eq 69
chk "unreadable PostgreSQL enumeration offers no manual move" bash -c '! grep -Fq "Option 2" <<< "$1"' _ "$G_OUT"
chk "unreadable PostgreSQL enumeration names the inaccessible path" grep -Fq 'cannot inspect /var/lib/postgresql' <<< "$G_OUT"
chk "unreadable PostgreSQL enumeration leaves data untouched" test "$BEFORE" = "$(tree_hash "$FX")"
gfx loop; g_mongo
SECONDS=0; guard_run; FIRST_OUT="$G_OUT"; FIRST_RC="$G_RC"; guard_run
chk "repeated refusal returns identical output" test "$FIRST_RC" -eq "$G_RC" -a "$FIRST_OUT" = "$G_OUT"
chk "repeated refusal finishes in under 5 seconds" test "$SECONDS" -lt 5
chk "findings use stable path records" grep -Eq '^FINDING mongodb /var/lib/mongodb$' <<< "$(uos_legacy_findings "$FX")"
chk "guard under set -Eeuo pipefail" bash -c 'set -Eeuo pipefail; trap "exit 99" ERR; log_error(){ :; }; log_warn(){ :; }; log_info(){ :; }; . "$1"; r=0; uos_legacy_guard "$2" || r=$?; [ "$r" -eq 69 ]' _ "$GUARD" "$WORK/g-mongo" 2>/dev/null

SYSTEM_FIX="$WORK/system-properties"; mkdir -p "$SYSTEM_FIX"
SYSTEM_FILE="$SYSTEM_FIX/system.properties"
SYSTEM_CANARY="$WORK/system-properties-target"
printf 'system_ip=192.0.2.1\nother=value\n' > "$SYSTEM_FILE"
printf 'canary remains intact\n' > "$SYSTEM_CANARY"
chmod 640 "$SYSTEM_FILE"
ln -s "$SYSTEM_CANARY" "$SYSTEM_FILE.tmp"
SYSTEM_INODE="$(stat -c '%i' "$SYSTEM_FILE")"
SYSTEM_MODE="$(stat -c '%a' "$SYSTEM_FILE")"
SYSTEM_OWNER="$(stat -c '%u:%g' "$SYSTEM_FILE")"
no_system_ip_staging_files() {
    local staged
    staged="$(find "$1" -maxdepth 1 -name 'system-properties.*' -print -quit)" || return 1
    [ -z "$staged" ]
}
system_ip_keeps_inode() { grep -Fxq 'system_ip=192.0.2.2' "$SYSTEM_FILE" && [ "$(stat -c '%i' "$SYSTEM_FILE")" = "$SYSTEM_INODE" ]; }
system_properties_keep_metadata() {
    [ "$(stat -c '%u:%g' "$SYSTEM_FILE")" = "$SYSTEM_OWNER" ] && [ "$(stat -c '%a' "$SYSTEM_FILE")" = "$SYSTEM_MODE" ]
}
SYSTEM_SED_BIN="$WORK/system-properties-sed-bin"; mkdir -p "$SYSTEM_SED_BIN"
SYSTEM_STAGE_MODE="$WORK/system-properties-stage-mode"
cat > "$SYSTEM_SED_BIN/sed" <<'SED_CHECK'
#!/bin/sh
source_file=""
for arg do source_file="$arg"; done
parent="${source_file%/*}"
staged="$(find "$parent" -maxdepth 1 -type f -name 'system-properties.*' -print -quit)" || exit 73
[ -n "$staged" ] || exit 73
stat -c '%a' "$staged" > "$STAGE_MODE_FILE" || exit 73
exec /bin/sed "$@"
SED_CHECK
chmod +x "$SYSTEM_SED_BIN/sed"
PATH="$SYSTEM_SED_BIN:$PATH" STAGE_MODE_FILE="$SYSTEM_STAGE_MODE" \
    update_system_ip_property "$SYSTEM_FILE" 192.0.2.2 "$SYSTEM_FIX"
chk "system IP update leaves a planted fixed-name symlink and target untouched" test -L "$SYSTEM_FILE.tmp" -a "$(cat "$SYSTEM_CANARY")" = 'canary remains intact'
chk "system IP update writes the value through the original inode" system_ip_keeps_inode
chk "system IP update preserves owner and mode" system_properties_keep_metadata
chk "system IP update stages with mode 600" grep -Fxq 600 "$SYSTEM_STAGE_MODE"
chk "system IP update removes its randomized staging file" no_system_ip_staging_files "$SYSTEM_FIX"

printf 'system_ip=192.0.2.1\nother=value\n' > "$SYSTEM_FILE"
SYSTEM_BEFORE="$(cat "$SYSTEM_FILE")"
no_system_ip_update() { ! update_system_ip_property "$1" "$2" "$3"; }
SYSTEM_STAGE_FAIL_BIN="$WORK/system-properties-stage-fail-bin"; mkdir -p "$SYSTEM_STAGE_FAIL_BIN"
printf '#!/bin/sh\nexit 73\n' > "$SYSTEM_STAGE_FAIL_BIN/sed"; chmod +x "$SYSTEM_STAGE_FAIL_BIN/sed"
PATH="$SYSTEM_STAGE_FAIL_BIN:$PATH" chk "system IP update reports a staging error" no_system_ip_update "$SYSTEM_FILE" 192.0.2.2 "$SYSTEM_FIX"
chk "staging failure leaves original properties unchanged" test "$(cat "$SYSTEM_FILE")" = "$SYSTEM_BEFORE"
chk "staging failure cleans its randomized file" no_system_ip_staging_files "$SYSTEM_FIX"

SYSTEM_PUBLISH_FAIL_BIN="$WORK/system-properties-publish-fail-bin"; mkdir -p "$SYSTEM_PUBLISH_FAIL_BIN"
printf '#!/bin/sh\nexit 73\n' > "$SYSTEM_PUBLISH_FAIL_BIN/cat"; chmod +x "$SYSTEM_PUBLISH_FAIL_BIN/cat"
PATH="$SYSTEM_PUBLISH_FAIL_BIN:$PATH" chk "system IP update reports a publish error" no_system_ip_update "$SYSTEM_FILE" 192.0.2.2 "$SYSTEM_FIX"
chk "publish failure cleans its randomized file" no_system_ip_staging_files "$SYSTEM_FIX"
chk "publish failure keeps the original inode, owner and mode" system_properties_keep_metadata

# --- UOS_SYSTEM_IP: entrypoint and diagnostics share one rule -----------------------------
SYSTEM_IP_CASES=(192.0.2.1 10.0.0.255 unifi.example.com nas 2001:db8::1 ::1 :: fe80::1 1:2:3:4:5:6:7:8 1:2:3:4:5:6:7::
    999.999.999.999 192.0.2 01.2.3.4 host..example host.example. -host ::::: 1:::2 1::2::3 1:2:3:4:5:6:7:8: 1:2:3:4:5:6:7:8:9 12345::1 example.123)
system_ip_parity() {
    local value want got
    for value in "${SYSTEM_IP_CASES[@]}"; do
        want="$(PYTHONPATH="$(dirname "$ENTRY")" python3 -c 'import sys; from uos_diagnostics.checks.configuration import _valid_host; print(int(_valid_host(sys.argv[1])))' "$value")"
        if is_valid_system_ip "$value"; then got=1; else got=0; fi
        [ "$got" = "$want" ] || { printf 'mismatch for %s: entrypoint %s, diagnostics %s\n' "$value" "$got" "$want" >&2; return 1; }
    done
}
chk "UOS_SYSTEM_IP validation agrees with the diagnostics on valid and invalid values" system_ip_parity
printf '%s passed, %s failed\n' "$N_PASS" "$N_FAIL"
[ "$N_FAIL" -eq 0 ]
