#!/bin/bash
# =============================================================================
#  diagnostics — UniFi OS Server Diagnostic Tool
#
#  ⚠  COMMUNITY PROJECT — NOT affiliated with Ubiquiti Inc.
#     UniFi® and Ubiquiti® are registered trademarks of Ubiquiti Inc.
#     This tool is maintained by Gill-Bates:
#     https://github.com/Gill-Bates/unifi-os-server
#
#  Usage:
#     docker exec -it <container> diagnostics
#
#  Exit codes:
#     0  all checks passed
#     1  one or more failures or warnings
#     2  preflight failed (required tools missing in image)
# =============================================================================
set -uo pipefail

# ---------------------------------------------------------------------------
# Colors — $'...' so they work as both format strings and %s arguments
# ---------------------------------------------------------------------------
R=$'\033[0m';     BOLD=$'\033[1m';  DIM=$'\033[2m'
BLUE=$'\033[38;5;33m';  CYAN=$'\033[38;5;45m';  GREEN=$'\033[38;5;35m'
YELLOW=$'\033[38;5;214m'; RED=$'\033[38;5;196m'; GRAY=$'\033[38;5;244m'
WHITE=$'\033[97m'

if [ ! -t 1 ] && [ "${FORCE_COLOR:-}" != "1" ]; then
    R="" BOLD="" DIM="" BLUE="" CYAN="" GREEN="" YELLOW="" RED="" GRAY="" WHITE=""
fi

# ---------------------------------------------------------------------------
# Spec thresholds
# Source: https://help.ui.com/hc/en-us/articles/34210126298775
#   RAM   : minimum 2 GB (official spec)
#   Disk  : 10 GB free at install time (spec) / 2 GB runtime floor (fail)
# ---------------------------------------------------------------------------
SPEC_RAM_MB=2048
SPEC_DISK_MB=10240

# Numeric overrides are validated; an invalid value falls back to the default and is
# reported as a warning row (ENV_NOTES) instead of aborting or breaking arithmetic later.
ENV_NOTES=()
num_env() {   # num_env <var> <default> <min> <max>: reads DIAGNOSTICS_<var>
    local name="DIAGNOSTICS_$1" def="$2" min="$3" max="$4" raw
    raw="${!name:-}"
    if [ -z "$raw" ]; then printf -v "$1" '%d' "$def"; return 0; fi
    if [[ "$raw" =~ ^[0-9]{1,9}$ ]] && [ $((10#$raw)) -ge "$min" ] && [ $((10#$raw)) -le "$max" ]; then
        printf -v "$1" '%d' $((10#$raw))
    else
        printf -v "$1" '%d' "$def"
        ENV_NOTES+=("${name}|invalid value '$(printf '%.40s' "$raw" | strip_ctl)' (expected an integer from ${min} to ${max}) — using default ${def}")
    fi
}

# A unit with at least this many restarts is reported as unstable.
RESTART_WARN_N=5

# Shared by the per-unit hints and the system-wide error summary.
OOM_REGEX='oom-kill|oom_reaper|Out of memory: (Kill|Killed) process|A process of this unit has been killed by the OOM killer'

# Removes terminal control characters from text taken from logs and files;
# tab and newline survive, UTF-8 text is untouched.
strip_ctl() { LC_ALL=C tr -d '\000-\010\013-\037\177'; }

# ---------------------------------------------------------------------------
# Dependency preflight — fail fast if required tools are missing.
# runuser is needed for PostgreSQL DB checks (section 4). The coreutils entries
# are Essential packages of the Debian/Ubuntu base of the runtime image, so they
# only fail on a broken image. hostname, uptime, dpkg and mktemp stay optional
# because the script degrades gracefully without them.
# ---------------------------------------------------------------------------
MISSING_TOOLS=()
for _tool in systemctl journalctl ss mountpoint df awk grep sed runuser timeout \
             cat head tail tr sort rm date uname; do
    command -v "$_tool" >/dev/null 2>&1 || MISSING_TOOLS+=("$_tool")
done
if [ ${#MISSING_TOOLS[@]} -gt 0 ]; then
    printf '%s%s✖  Missing required tools: %s%s\n' "$RED" "$BOLD" "${MISSING_TOOLS[*]}" "$R"
    printf '   Report this with your architecture (%s) at:\n' "$(uname -m)"
    printf '   https://github.com/Gill-Bates/unifi-os-server/issues\n'
    exit 2
fi

num_env WARN_RAM_MB 3072 1 4194304
num_env CRIT_DISK_MB 2048 1 4194304
# Upper bound on journal lines pulled into memory. A crash-looping unit can fill
# the journal faster than this tool can summarise it, and the whole block is held
# in a shell variable — unbounded, that gets the diagnostics OOM-killed exactly
# when it is needed. Only the newest 50 are ever displayed anyway.
num_env JOURNAL_MAX_LINES 5000 1 1000000
# Bounds every blocking query; the budget keeps the whole run under the 120 s outer
# timeout of build.sh (budget + one kill grace + rendering).
num_env QUERY_TIMEOUT 5 1 60
num_env TIME_BUDGET 90 1 110
LONG_TIMEOUT=$(( QUERY_TIMEOUT * 3 ))

# ---------------------------------------------------------------------------
# State counters & result buffer
# TABLE_ROWS entries: "STATUS|CATEGORY|LABEL|NOTE"
# DETAIL_LINES: per-row journal/hint output, flushed after table
# ---------------------------------------------------------------------------
ISSUES=0
WARNINGS=0
JOURNAL_ERR_FILE=""

trap '[ -z "$JOURNAL_ERR_FILE" ] || rm -f -- "$JOURNAL_ERR_FILE"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
TABLE_ROWS=()
DETAIL_LINES=()

# ---------------------------------------------------------------------------
# Row collectors — do NOT print immediately
# ---------------------------------------------------------------------------
row_ok()   { TABLE_ROWS+=( "OK|${_CAT}|${1}|${2:-}" ); }
row_warn() { TABLE_ROWS+=( "WARN|${_CAT}|${1}|${2:-}" ); WARNINGS=$((WARNINGS+1)); }
row_fail() { TABLE_ROWS+=( "FAIL|${_CAT}|${1}|${2:-}" ); ISSUES=$((ISSUES+1)); }
row_info() { TABLE_ROWS+=( "INFO|${_CAT}|${1}|${2:-}" ); }

# Append a detail/hint line linked to the last table row index
detail_line() { DETAIL_LINES+=( "${#TABLE_ROWS[@]}|   ${1}" ); }
hint_line()   { DETAIL_LINES+=( "${#TABLE_ROWS[@]}|💡 ${1}" ); }
log_line()    { DETAIL_LINES+=( "${#TABLE_ROWS[@]}|   │ ${1}" ); }

# A check that could not be carried out is a warning, never a finding about the system.
row_nc() { row_warn "$1" "NOT CHECKABLE — ${2}"; }

# ---------------------------------------------------------------------------
# q <cmd...> — run a blocking query with a time limit. Sets Q_OUT, Q_RC, Q_NC
# (1 = could not be checked: timeout, tool error or exhausted budget) and Q_REASON.
# QT overrides the per-call limit, QERR keeps stderr in a file.
# ---------------------------------------------------------------------------
Q_OUT=""; Q_RC=0; Q_NC=0; Q_REASON=""
q() {
    local t="${QT:-$QUERY_TIMEOUT}" left=$(( TIME_BUDGET - SECONDS ))
    [ "$left" -lt "$t" ] && t=$left
    Q_OUT=""; Q_RC=0; Q_NC=0; Q_REASON=""
    if [ "$t" -lt 1 ]; then
        Q_NC=1; Q_REASON="time budget of ${TIME_BUDGET}s exhausted"
        return 0
    fi
    Q_OUT="$(timeout -k 1 "$t" "$@" 2>"${QERR:-/dev/null}" </dev/null)"; Q_RC=$?
    if [ "$Q_RC" -eq 124 ] || [ "$Q_RC" -eq 137 ]; then
        Q_NC=1; Q_REASON="timed out after ${t}s"
    elif [ "$Q_RC" -ge 125 ]; then
        Q_NC=1; Q_REASON="could not be run (exit ${Q_RC})"
    elif [ "$Q_RC" -ne 0 ]; then
        Q_REASON="exit status ${Q_RC}"
    fi
    return 0
}

# One failed or hung systemctl call makes every later one pointless, so it disables them.
SYSTEMD_OK=1; SYSTEMD_REASON=""
sctl() {
    if [ "$SYSTEMD_OK" -ne 1 ]; then
        Q_OUT=""; Q_RC=0; Q_NC=1; Q_REASON="$SYSTEMD_REASON"
        return 0
    fi
    q systemctl "$@"
    if [ "$Q_NC" -eq 1 ]; then
        SYSTEMD_OK=0; SYSTEMD_REASON="systemctl ${Q_REASON}"; Q_REASON="$SYSTEMD_REASON"
    fi
    return 0
}

# unit_probe <svc> — sets UNIT_STATUS to found, missing or nc (with Q_REASON).
unit_probe() {
    sctl cat "${1}.service"
    if   [ "$Q_NC" -eq 1 ]; then UNIT_STATUS=nc
    elif [ "$Q_RC" -eq 0 ]; then UNIT_STATUS=found
    else                         UNIT_STATUS=missing
    fi
}

# unit_restarts <svc> — sets RESTART_N (0 when unreadable) and RESTART_NC to a reason or "".
unit_restarts() {
    RESTART_N=0; RESTART_NC=""
    sctl show "$1" -p NRestarts --value
    if [ "$Q_NC" -eq 1 ]; then RESTART_NC="$Q_REASON"
    elif [[ "$Q_OUT" =~ ^[0-9]+$ ]]; then RESTART_N="$Q_OUT"
    fi
}

# ---------------------------------------------------------------------------
# render_table — prints all collected rows as a formatted table, then flushes
# detail lines that belong to non-OK rows underneath.
# ---------------------------------------------------------------------------
render_table() {
    local section_title="$1"
    printf "\n%s%s▶ %s%s\n" "$BLUE" "$BOLD" "$section_title" "$R"

    # Calculate column widths
    local w_label=5 w_note=4
    local i
    for i in "${!TABLE_ROWS[@]}"; do
        local row="${TABLE_ROWS[$i]}"
        local lbl note
        IFS='|' read -r _ _ lbl note <<< "$row"
        [ ${#lbl}  -gt $w_label ] && w_label=${#lbl}
        [ ${#note} -gt $w_note  ] && w_note=${#note}
    done

    local dashes
    printf -v dashes '%*s' $((w_label + w_note + 10)) ''
    dashes="${dashes// /-}"

    # Header
    printf "%s  %-3s  %-*s  %s%s\n" \
        "$GRAY" "   " "$w_label" "Check" "Info" "$R"
    printf "%s  %s%s\n" "$GRAY" "$dashes" "$R"

    # Rows
    for i in "${!TABLE_ROWS[@]}"; do
        local row="${TABLE_ROWS[$i]}"
        local status lbl note icon color
        # Field 2 is the category; it is not rendered in the table.
        IFS='|' read -r status _ lbl note <<< "$row"
        local note_display
        note_display="$(printf '%s' "$note" | strip_ctl | sed 's/--/-/g')"
        case "$status" in
            OK)   icon="✔"; color="$GREEN"  ;;
            WARN) icon="⚠"; color="$YELLOW" ;;
            FAIL) icon="✖"; color="$RED"    ;;
            INFO) icon="·"; color="$GRAY"   ;;
        esac
        printf "  %s%s%s  %-*s  %s%s%s\n" \
            "$color" "$icon" "$R" \
            "$w_label" "$lbl" \
            "$DIM" "$note_display" "$R"

        # Print any detail lines that belong to this row index (1-based)
        local row_idx=$(( i + 1 ))
        local dl
        for dl in "${DETAIL_LINES[@]+"${DETAIL_LINES[@]}"}"; do
            local dl_idx dl_text
            IFS='|' read -r dl_idx dl_text <<< "$dl"
            if [ "$dl_idx" -eq "$row_idx" ]; then
                printf "  %s     %s%s\n" "$CYAN" "$(printf '%s' "$dl_text" | strip_ctl)" "$R"
            fi
        done
    done
    printf "%s  %s%s\n" "$GRAY" "$dashes" "$R"

    # Reset buffers for next section
    TABLE_ROWS=()
    DETAIL_LINES=()
}

# ---------------------------------------------------------------------------
# analyze_journal <svc>
# Appends journal context + root-cause hints to DETAIL_LINES for the
# last row that was added to TABLE_ROWS.
# Pattern priority: SIGABRT > SIGSEGV > OOM > RabbitMQ > Perm > Port > DB > TLS
# Crash-loop counter always appended if elevated.
# ---------------------------------------------------------------------------
analyze_journal() {
    local svc="$1"
    local log
    q journalctl -u "$svc" -n 40 --no-pager --output=short-iso
    [ "$Q_NC" -eq 1 ] && { detail_line "Journal NOT CHECKABLE for ${svc} (${Q_REASON})."; return; }
    log="$Q_OUT"
    [ -z "$log" ] && { detail_line "No journal data for ${svc}."; return; }

    detail_line "Last journal entries:"
    # Process substitution keeps the loop in the main shell, so log_line
    # can append to DETAIL_LINES.
    while IFS= read -r line; do
        log_line "$line"
    done < <(printf '%s\n' "$log" | tail -15)

    if   grep -qE 'status=6/ABRT' <<< "$log"; then
        hint_line "SIGABRT (status=6): the service aborted; the signal alone does not show why."
        hint_line "Read the journal above for the cause first. Do not delete service state;"
        hint_line "if recovery needs it, follow that service's procedure on a backed-up copy."
    elif grep -qE 'status=11/SEGV' <<< "$log"; then
        hint_line "SIGSEGV (status=11): null pointer or bad memory access."
        hint_line "Check for a newer upstream UniFi OS release."
    elif grep -qiE "$OOM_REGEX" <<< "$log"; then
        hint_line "OOM kill: container has insufficient memory."
        hint_line "Run: docker stats  — then raise memory limit in docker-compose.yaml."
    elif grep -qiE 'epmd|erlang|beam\.smp' <<< "$log"; then
        # Gate on rabbitmq-server to avoid false positives from other Erlang users.
        # The signature does not prove stale state, so no deletion is advised first.
        if [ "$svc" = "rabbitmq-server" ]; then
            hint_line "RabbitMQ/Erlang crash — the signature alone does not show the cause."
            hint_line "Read the concrete RabbitMQ error above; check free disk space and the"
            hint_line "ownership of /var/lib/rabbitmq before changing anything."
            hint_line "Manual escalation only, if mnesia state is the proven cause: stop the service,"
            hint_line "back up /var/lib/rabbitmq/mnesia (cp -a) and keep it so it can be restored."
        else
            hint_line "Erlang/BEAM crash in ${svc}. Check service logs for details."
        fi
    elif grep -qiE 'permission denied|EACCES' <<< "$log"; then
        hint_line "Permission denied. Check volume ownership:"
        hint_line "docker exec <container> ls -la /var/lib/ /data/"
    elif grep -qiE 'bind\(\) failed|Address already in use|EADDRINUSE' <<< "$log"; then
        hint_line "Port conflict — another process holds the socket."
        hint_line "Check: docker exec <container> ss -tlnp"
    elif grep -qiE 'connection refused|could not connect to server|ECONNREFUSED' <<< "$log"; then
        hint_line "Cannot reach database. Check:"
        hint_line "systemctl status 'postgresql@*' mongodb"
    elif grep -qiE 'certificate.*error|tls handshake|ssl.*error|x509' <<< "$log"; then
        hint_line "TLS/certificate error. Check cert files in:"
        hint_line "/etc/rabbitmq/ssl/  and  /data/unifi-core/config/http/"
    fi

    local rc
    rc="$(grep -oE 'restart counter is at [0-9]+' <<< "$log" \
        | grep -oE '[0-9]+' | tail -1 || true)"
    if [ -n "$rc" ] && [ "$rc" -ge "$RESTART_WARN_N" ]; then
        hint_line "Crash loop: service has restarted ${rc} times."
        hint_line "Causes: missing config, port conflict, OOM, or corrupt data."
    fi
}

# ---------------------------------------------------------------------------
# Banner
# ---------------------------------------------------------------------------
printf '%b' "${BLUE}${BOLD}"
cat << 'BANNER'
             _  __ _       _ _                             _   _          
 _   _ _ __ (_)/ _(_)   __| (_) __ _  __ _ _ __   ___  ___| |_(_) ___ ___ 
| | | | '_ \| | |_| |  / _` | |/ _` |/ _` | '_ \ / _ \/ __| __| |/ __/ __|
| |_| | | | | |  _| | | (_| | | (_| | (_| | | | | (_) \__ \ |_| | (__\__ \
 \__,_|_| |_|_|_| |_|  \__,_|_|\__,_|\__, |_| |_|\___/|___/\__|_|\___|___/
                                     |___/                                
BANNER
printf '%b' "${R}"
printf "  ${GRAY}────────────────────────────────────────────────────${R}\n"
printf "  ${DIM}Diagnostics${R}  ${CYAN}https://github.com/Gill-Bates/unifi-os-server${R}\n"
printf "  ${GRAY}────────────────────────────────────────────────────${R}\n"
printf '\n'
printf "  ${GRAY}⚠ This tool is NOT affiliated with Ubiquiti Inc.${R}\n"
printf "  ${GRAY}   UniFi® is a registered trademark of Ubiquiti Inc.${R}\n"
printf '\n'
printf "  ${GRAY}Timestamp : ${R}${CYAN}%s${R}\n" "$(date '+%Y-%m-%dT%H:%M:%S %Z')"
printf "  ${GRAY}Container : ${R}${WHITE}%s${R}\n" "$(hostname 2>/dev/null || echo unknown)"
_ARCH="$(uname -m)"
printf "  ${GRAY}Image     : ${R}${WHITE}%s (%s)${R}\n" "${UOS_SERVER_VERSION:-unknown}" "$_ARCH"

# ===========================================================================
# 0. SYSTEM RESOURCES
# Thresholds derived from official spec:
# https://help.ui.com/hc/en-us/articles/34210126298775-Self-Hosting-UniFi
#   RAM  : minimum 2 GB | warn below 3 GB (OOM-prone under real load)
#   Disk : 10 GB free = install spec (warn) | 2 GB = runtime floor (fail)
# ===========================================================================
_CAT="Resources"

for _note in "${ENV_NOTES[@]+"${ENV_NOTES[@]}"}"; do
    row_warn "${_note%%|*}" "${_note#*|}"
done

# RAM — prefer cgroup memory limit over host total (reflects container reality)
CG_PATH="$(awk -F: '$1=="0"{print $3}' /proc/self/cgroup 2>/dev/null || echo '')"
MEM_MAX="$(cat "/sys/fs/cgroup${CG_PATH}/memory.max" 2>/dev/null || echo 'max')"
HOST_MEM_MB="$(awk '/^MemTotal:/{print int($2/1024)}' /proc/meminfo 2>/dev/null || echo 0)"

if [ "$MEM_MAX" = "max" ]; then
    MEM_MB="$HOST_MEM_MB"
    MEM_SRC="host total, no container limit set"
else
    MEM_MB=$(( MEM_MAX / 1024 / 1024 ))
    MEM_SRC="container limit"
fi

if   [ "$MEM_MB" -lt "$SPEC_RAM_MB" ]; then
    row_fail "RAM" "${MEM_MB} MB (${MEM_SRC}) — below official minimum of ${SPEC_RAM_MB} MB"
    hint_line "Increase the container memory limit or add more host RAM."
elif [ "$MEM_MB" -lt "$WARN_RAM_MB" ]; then
    row_warn "RAM" "${MEM_MB} MB (${MEM_SRC}) — meets spec minimum, OOM-prone under load"
    hint_line "MongoDB + PostgreSQL + RabbitMQ + JVM often exceed 2 GB. Recommend ≥3 GB."
else
    row_ok   "RAM" "${MEM_MB} MB (${MEM_SRC})"
fi

# Disk — check the data volume (primary write target)
DATA_DIR_DEFAULT="/var/lib"
DATA_DIR="${DIAGNOSTICS_DATA_DIR:-$DATA_DIR_DEFAULT}"
if [ "${#DATA_DIR}" -gt 4096 ] || ! [[ "$DATA_DIR" =~ ^/[^[:cntrl:]]*$ ]]; then
    row_warn "DIAGNOSTICS_DATA_DIR" "invalid value (expected an absolute path without control characters, at most 4096 characters) — using default ${DATA_DIR_DEFAULT}"
    DATA_DIR="$DATA_DIR_DEFAULT"
fi
q df -P -k "$DATA_DIR"
DISK_FREE_MB=""
[ "$Q_NC" -eq 1 ] || DISK_FREE_MB="$(awk 'NR==2 && $4 ~ /^[0-9]+$/ {print int($4/1024)}' <<< "$Q_OUT")"
if   [ -z "${DISK_FREE_MB:-}" ]; then
    row_nc "Disk" "free space on ${DATA_DIR} unknown (df ${Q_REASON:-returned no usable output})"
elif [ "$DISK_FREE_MB" -lt "$CRIT_DISK_MB" ]; then
    row_fail "Disk" "${DISK_FREE_MB} MB free on ${DATA_DIR} — databases will degrade or stop"
    hint_line "Free disk space immediately. MongoDB and PostgreSQL will corrupt data on full disk."
elif [ "$DISK_FREE_MB" -lt "$SPEC_DISK_MB" ]; then
    row_warn "Disk" "${DISK_FREE_MB} MB free on ${DATA_DIR} — spec recommends ≥${SPEC_DISK_MB} MB free"
    hint_line "Official spec: at least 10 GB free. Monitor and expand before it runs out."
else
    row_ok   "Disk" "${DISK_FREE_MB} MB free on ${DATA_DIR}"
fi

render_table "System Resources  (spec: ≥2 GB RAM, ≥10 GB disk)"

# ===========================================================================
# 1. SYSTEM
# ===========================================================================
_CAT="System"

if [ -f /sys/fs/cgroup/cgroup.controllers ]; then
    row_ok  "cgroup v2"         "active"
else
    row_warn "cgroup v2"        "not detected"
    hint_line "Ensure Docker host uses cgroup v2 and 'cgroup: host' is set in compose."
fi

PID1="$(cat /proc/1/comm 2>/dev/null || echo 'unknown')"
if [ "$PID1" = "systemd" ]; then
    row_ok  "PID 1"             "systemd"
else
    row_fail "PID 1"            "${PID1} (systemd expected)"
    hint_line "Container did not start correctly. Check: docker logs <container>"
fi

row_ok "Uptime"                 "$(uptime -p 2>/dev/null || echo 'n/a')"
row_ok "Architecture"           "$(dpkg --print-architecture 2>/dev/null || uname -m)"

render_table "System"

# ===========================================================================
# 2. UNIFI SERVICES
# ===========================================================================
_CAT="UniFi Services"

UNIFI_SERVICES=(
    "unifi-core:UniFi Core:required"
    "unifi:UniFi Network:required"
    "ulp-go:ULP / Protect:optional"
    "uid-agent:Identity Agent:optional"
    "ucs-agent:Credential Server Agent:optional"
    "unifi-directory:UniFi Directory:optional"
    "unifi-credential-server:Credential Server:optional"
)

# Probe once: with systemd unreachable every per-unit result would be a false "not found".
sctl is-system-running
if [ "$Q_NC" -eq 0 ] && [ "$Q_RC" -ne 0 ] && [[ -z "$Q_OUT" || "$Q_OUT" = offline || "$Q_OUT" = unknown ]]; then
    SYSTEMD_OK=0; SYSTEMD_REASON="systemctl cannot reach systemd (exit ${Q_RC})"
fi

for entry in "${UNIFI_SERVICES[@]}"; do
    svc="${entry%%:*}"; rest="${entry#*:}"; label="${rest%%:*}"; tier="${rest##*:}"

    unit_probe "$svc"
    if [ "$UNIT_STATUS" = nc ]; then
        row_nc "$label" "$Q_REASON"
        continue
    elif [ "$UNIT_STATUS" = missing ]; then
        [ "$tier" = "required" ] \
            && row_fail "$label" "unit not found — image may be incomplete" \
            || row_info "$label" "not installed (optional)"
        continue
    fi

    sctl is-active "${svc}"
    if [ "$Q_NC" -eq 1 ]; then row_nc "$label" "service state unknown (${Q_REASON})"; continue; fi
    STATE="$Q_OUT"

    case "$STATE" in
        active)
            unit_restarts "$svc"
            if [ -n "$RESTART_NC" ]; then
                row_nc "$label" "running, restart count unknown (${RESTART_NC})"
            elif [ "$RESTART_N" -ge "$RESTART_WARN_N" ]; then
                row_warn "$label" "active but restarted ${RESTART_N}x — unstable"
                analyze_journal "${svc}"
            else
                row_ok "$label" "running"
            fi ;;
        activating) row_warn "$label" "still starting (activating)" ;;
        failed)
            row_fail "$label" "FAILED"
            analyze_journal "${svc}" ;;
        inactive)
            sctl is-enabled "${svc}"
            if [ "$Q_NC" -eq 1 ]; then ENABLED=""; else ENABLED="$Q_OUT"; fi
            if [ "$tier" = "required" ]; then
                case "$ENABLED" in
                    enabled)  row_fail "$label" "inactive but enabled — required service is not running" ;;
                    disabled) row_fail "$label" "inactive and disabled — required service is disabled" ;;
                    *)        row_fail "$label" "inactive (enablement: ${ENABLED:-unknown}) — required service is not running" ;;
                esac
                analyze_journal "${svc}"
            elif [ "$ENABLED" = "disabled" ]; then
                row_info "$label" "inactive (disabled)"
            else
                row_warn "$label" "inactive but enabled"; analyze_journal "${svc}"
            fi ;;
        "") row_nc "$label" "service state unknown (systemctl returned no state)" ;;
        *) row_warn "$label" "unknown state: ${STATE}" ;;
    esac
done

render_table "UniFi Services"

# ===========================================================================
# 3. SUPPORTING SERVICES
# ===========================================================================
_CAT="Supporting Services"

# Same rule as detect_pg_major in uos-entrypoint.sh (exactly one installed major);
# not sourced because the entrypoint runs its startup logic on load.
detect_pg_major() {
    local -a majors=()
    local d
    for d in /usr/lib/postgresql/*/bin/postgres; do
        [ -x "$d" ] || continue
        d="${d#/usr/lib/postgresql/}"
        majors+=("${d%%/*}")
    done
    [ "${#majors[@]}" -eq 1 ] || return 1
    printf '%s\n' "${majors[0]}"
}

PG_MAJOR=""
PG_UNIT=""
SUPPORT_SERVICES=()
if PG_MAJOR="$(detect_pg_major)"; then
    PG_UNIT="postgresql@${PG_MAJOR}-main"
    SUPPORT_SERVICES+=("${PG_UNIT}:PostgreSQL:required")
else
    PG_MAJOR=""
    row_warn "PostgreSQL" "version not determinable (expected exactly one /usr/lib/postgresql/<major>/bin/postgres) — checks skipped"
fi
SUPPORT_SERVICES+=(
    "mongodb:MongoDB:required"
    "rabbitmq-server:RabbitMQ:required"
    "nginx:nginx:required"
)

for entry in "${SUPPORT_SERVICES[@]}"; do
    svc="${entry%%:*}"; rest="${entry#*:}"; label="${rest%%:*}"; tier="${rest##*:}"

    unit_probe "$svc"
    if [ "$UNIT_STATUS" = nc ]; then
        row_nc "$label" "$Q_REASON"
        continue
    elif [ "$UNIT_STATUS" = missing ]; then
        [ "$tier" = "required" ] \
            && row_fail "$label" "unit not found — image may be incomplete" \
            || row_info "$label" "not installed (optional)"
        continue
    fi

    sctl is-active "${svc}"
    if [ "$Q_NC" -eq 1 ]; then row_nc "$label" "service state unknown (${Q_REASON})"; continue; fi
    STATE="$Q_OUT"

    case "$STATE" in
        active)
            unit_restarts "$svc"
            if [ -n "$RESTART_NC" ]; then
                row_nc "$label" "running, restart count unknown (${RESTART_NC})"
            elif [ "$RESTART_N" -ge "$RESTART_WARN_N" ]; then
                row_warn "$label" "active but restarted ${RESTART_N}x — crash loop"
                analyze_journal "${svc}"
            else
                row_ok "$label" "running"
            fi ;;
        failed)
            row_fail "$label" "FAILED"
            analyze_journal "${svc}" ;;
        activating) row_warn "$label" "still starting (activating)" ;;
        "")         row_nc "$label" "service state unknown (systemctl returned no state)" ;;
        *)          row_warn "$label" "state: ${STATE}" ;;
    esac
done

render_table "Supporting Services"

# ===========================================================================
# 4. POSTGRESQL DATABASES
# ===========================================================================
_CAT="PostgreSQL"

PG_BIN="/usr/lib/postgresql/${PG_MAJOR}/bin"
PG_DATA="/var/lib/postgresql/${PG_MAJOR}/main"

if [ -z "$PG_MAJOR" ]; then
    row_warn "Databases" "PostgreSQL version not determinable — database checks not executable"
elif [ ! -f "${PG_DATA}/PG_VERSION" ]; then
    row_fail "Cluster" "not initialized — ${PG_DATA}/PG_VERSION missing"
    hint_line "Preseed step may have failed. Check: docker logs <container>"
elif sctl is-active --quiet "${PG_UNIT}"; [ "$Q_NC" -eq 1 ]; then
    row_nc "Databases" "PostgreSQL state unknown (${Q_REASON}) — database checks not executable"
elif [ "$Q_RC" -ne 0 ]; then
    row_warn "Databases" "PostgreSQL not running — skipped"
else
    MISSING_HINT_DONE=0
    # One query: its exit status is judged apart from its result, so a failed or hung
    # psql is "not checkable" and only a successful query can prove a database absent.
    QT="$LONG_TIMEOUT" q runuser -u postgres -- "${PG_BIN}/psql" -tAc "SELECT datname FROM pg_database"
    if [ "$Q_NC" -eq 1 ] || [ "$Q_RC" -ne 0 ]; then
        row_nc "Databases" "psql query failed (${Q_REASON}) — database presence unknown"
    else
        PG_DBS="$Q_OUT"
        # Not a mirror of db_configs in uos-entrypoint.sh: services create their own databases
        # in the live cluster (${PG_DATA}); unifi-credential-server is not shipped, so it is not checked.
        for db in "ulp-go" "ulp-go-syslog" "uid" \
                  "ucs-agent" "unifi-directory" "unifi-identity-update"; do
            if grep -qxF -- "$db" <<< "$PG_DBS"; then
                row_ok  "$db" "present"
            else
                row_fail "$db" "MISSING"
                if [ "$MISSING_HINT_DONE" -eq 0 ]; then
                    hint_line "Missing databases cause service failures. Restart container to re-trigger preseed."
                    MISSING_HINT_DONE=1
                fi
            fi
        done
    fi
fi

render_table "PostgreSQL Databases"

# ===========================================================================
# 5. NETWORK LISTENERS
# Per official port reference + spec (TCP 8080, UDP 3478, TCP 443).
# Note: this checks whether the container is listening. A green result does
# NOT guarantee reachability from outside — host firewall rules and
# docker-compose "ports:" mappings are outside the container's view.
# ===========================================================================
_CAT="Listeners"

q ss -tulnH
LISTENERS="$Q_OUT"

# format: "proto:port:label"
PORT_LIST=(
    "tcp:443:Web UI / HTTPS (host→11443)"
    "tcp:8080:Device Inform"
    "tcp:8443:UniFi Network API"
    "udp:3478:STUN — device adoption"
    "udp:10003:Device discovery"
)

if [ "$Q_NC" -eq 1 ] || [ "$Q_RC" -ne 0 ]; then
    row_nc "Listeners" "ss failed (${Q_REASON}) — listening ports unknown"
else
    for entry in "${PORT_LIST[@]}"; do
        IFS=':' read -r proto port label <<< "$entry"
        # Column 5 of 'ss -tulnH' is the local address; other columns hold queue sizes.
        if awk -v p="$proto" -v n="$port" '$1==p { a=$5; sub(/.*:/, "", a); if (a==n) f=1 } END { exit !f }' <<< "$LISTENERS"; then
            row_ok  "${port}/${proto}" "${label}"
        else
            row_fail "${port}/${proto}" "NOT listening — ${label}"
            hint_line "Check which service owns this port and review its journal."
            hint_line "If listening: verify host firewall and 'ports:' mapping in docker-compose.yaml."
        fi
    done
fi

render_table "Network Listeners"

# ===========================================================================
# 6. BIND-MOUNTS & VOLUME PATHS
# All entries below are declared as required volumes in docker-compose.yaml.
# There is currently no optional mount in the project — every path here must
# exist and be bind-mounted for persistent data to survive container recreation.
# ===========================================================================
_CAT="Volumes"

# "path:label"
VOLUME_LIST=(
    "/persistent:Persistent config"
    "/var/log:Log files"
    "/data:Application data"
    "/srv:Srv data"
    "/var/lib/unifi:UniFi data"
    "/var/lib/postgresql:PostgreSQL data"
    "/var/lib/mongodb:MongoDB data"
    "/etc/rabbitmq/ssl:RabbitMQ SSL certs"
)

for entry in "${VOLUME_LIST[@]}"; do
    mnt="${entry%%:*}"; label="${entry#*:}"

    if ! [ -d "$mnt" ]; then
        row_fail "$label" "path does not exist: ${mnt}"
        hint_line "Create the directory and add a bind-mount in docker-compose.yaml."
        continue
    fi

    q mountpoint -q "$mnt"
    if [ "$Q_NC" -eq 1 ]; then
        row_nc "$label" "mount state unknown (${Q_REASON}: ${mnt})"
    elif [ "$Q_RC" -eq 0 ]; then
        q df -k --output=avail "$mnt"
        AVAIL_KB=""
        [ "$Q_NC" -eq 1 ] || AVAIL_KB="$(tail -1 <<< "$Q_OUT" | tr -d ' ')"
        # No output, a header only or a failed df is not a reading: never report it as 0 MB free.
        if ! [[ "$AVAIL_KB" =~ ^[0-9]+$ ]]; then
            row_nc "$label" "free space not determinable (${Q_REASON:-df returned no number}: ${mnt})"
            continue
        fi
        AVAIL_MB=$(( AVAIL_KB / 1024 ))
        if   [ "$AVAIL_MB" -lt "$CRIT_DISK_MB" ]; then
            row_fail "$label" "CRITICAL: ${AVAIL_MB} MB free (${mnt})"
            hint_line "Disk critically low — services may crash or corrupt data."
        elif [ "$AVAIL_MB" -lt "$SPEC_DISK_MB" ]; then
            row_warn "$label" "${AVAIL_MB} MB free (${mnt}) — spec recommends >= ${SPEC_DISK_MB} MB"
        else
            row_ok   "$label" "${AVAIL_MB} MB free (${mnt})"
        fi
    else
        row_warn "$label" "not bind-mounted — data lost when container is recreated"
        hint_line "Add a volume mount for '${mnt}' in docker-compose.yaml."
    fi
done

render_table "Bind-Mounts & Volume Paths"

# ===========================================================================
# 7. CONFIGURATION
# ===========================================================================
_CAT="Config"

if [ -f /data/uos_uuid ]; then
    # Bounded read: /data is a user-supplied bind mount, and a corrupt or
    # oversized file there must not be slurped into memory whole. A UUID is 36
    # characters; 128 leaves room for whitespace without risking anything.
    UUID="$(head -c 128 /data/uos_uuid 2>/dev/null || true)"
    # The entrypoint generates a random UUID and sets the version nibble to '5'
    # (cosmetic — UniFi only validates the format, not the generation algorithm).
    # Accept version 1-5 to stay valid if Ubiquiti changes the generator upstream.
    printf '%s' "$UUID" | grep -Eq \
        '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$' \
        && row_ok  "UOS UUID" "$UUID" \
        || { row_fail "UOS UUID" "invalid format: ${UUID}"; }
else
    row_fail "UOS UUID" "missing"
    hint_line "Generated on first boot. Check: docker logs <container>"
fi

[ -f /usr/lib/version ] \
    && row_ok  "Version file" "$(cat /usr/lib/version)" \
    || row_fail "Version file" "missing"

[ -f /usr/lib/platform ] \
    && row_ok  "Platform"     "$(cat /usr/lib/platform)" \
    || row_fail "Platform"    "missing"

# Console identity. unifi-core aborts with "Unsupported console model" and
# crash-loops when this cannot be resolved, which otherwise only shows up as an
# inactive service with no stated cause.
#
# Probe the resolved outcome through ubnt-tools instead of the files it happens
# to read: up to 5.1.21 it derived the model from /usr/lib/version, since 5.1.37
# from /usr/lib/app_model. Checking the outcome survives the next such move.
if [ -x /sbin/ubnt-tools ]; then
    QT="$LONG_TIMEOUT" q /sbin/ubnt-tools id
    CONSOLE_MODEL=""
    [ "$Q_NC" -eq 1 ] || CONSOLE_MODEL="$(awk -F= '$1=="board.shortname"{print $2; exit}' <<< "$Q_OUT")"
    if [ "$Q_NC" -eq 1 ]; then
        row_nc "Console model" "ubnt-tools id ${Q_REASON}"
    elif [ -n "$CONSOLE_MODEL" ]; then
        row_ok "Console model" "$CONSOLE_MODEL"
    else
        row_fail "Console model" "unresolved — unifi-core cannot start"
        hint_line "unifi-core aborts with 'Unsupported console model' and crash-loops."
        hint_line "ubnt-tools found no model; inspect /usr/lib/app_model and /usr/lib/product_name."
    fi
else
    row_info "Console model" "ubnt-tools not present — skipped"
fi

SYSPROPS="/var/lib/unifi/system.properties"
if [ -f "$SYSPROPS" ]; then
    # Bounded read, last definition wins (Java properties semantics).
    mapfile -t SYSTEM_IPS < <(head -c 65536 "$SYSPROPS" 2>/dev/null \
        | sed -nE 's/^system_ip=[[:space:]]*(.*[^[:space:]])?[[:space:]]*$/\1/p')
    SYSTEM_IP=""
    [ "${#SYSTEM_IPS[@]}" -eq 0 ] || SYSTEM_IP="${SYSTEM_IPS[${#SYSTEM_IPS[@]}-1]}"
    if [ -z "$SYSTEM_IP" ]; then
        row_warn "system_ip" "not set in system.properties"
        hint_line "Set UOS_SYSTEM_IP in docker-compose.yaml for device adoption."
    elif ! [[ "$SYSTEM_IP" =~ ^[A-Za-z0-9._:-]{1,253}$ ]]; then
        row_warn "system_ip" "invalid value in system.properties (${#SYSTEM_IP} characters, not an IP address or hostname)"
        hint_line "Set UOS_SYSTEM_IP in docker-compose.yaml for device adoption."
    elif [ "${#SYSTEM_IPS[@]}" -gt 1 ]; then
        row_ok  "system_ip" "$SYSTEM_IP (key defined multiple times, last value used)"
    else
        row_ok  "system_ip" "$SYSTEM_IP"
    fi
else
    row_warn "system_ip" "system.properties missing"
    hint_line "Devices cannot adopt without system_ip. Set UOS_SYSTEM_IP in compose."
fi

render_table "Configuration"

# ===========================================================================
# 8. RECENT ERRORS  (last 15 min, all units)
# ===========================================================================
printf "\n%s%s▶ Recent Errors %s(last 15 min, all units)%s\n" \
    "$BLUE" "$BOLD" "$DIM" "$R"
printf "%s  ──────────────────────────────────────────────%s\n" "$GRAY" "$R"

sctl is-active --quiet systemd-journald
if [ "$Q_NC" -eq 1 ]; then
    printf "  %s⚠%s  NOT CHECKABLE — journald state unknown (%s)\n" "$YELLOW" "$R" "$Q_REASON"
    WARNINGS=$((WARNINGS+1))
elif [ "$Q_RC" -ne 0 ]; then
    printf "  %s⚠%s  journald not running — cannot read error log\n" "$YELLOW" "$R"
    WARNINGS=$((WARNINGS+1))
else
    JOURNAL_ERR_FILE="$(mktemp 2>/dev/null || true)"
    if [ -n "$JOURNAL_ERR_FILE" ]; then
        QT="$LONG_TIMEOUT" QERR="$JOURNAL_ERR_FILE" q journalctl --since "15 minutes ago" -p err..emerg \
            -n "$JOURNAL_MAX_LINES" --no-pager --output=short-iso
        RAW_SYS_ERRORS="$Q_OUT"
    fi
    if [ -z "$JOURNAL_ERR_FILE" ] || [ "$Q_NC" -eq 1 ] || [ "$Q_RC" -ne 0 ]; then
        JOURNAL_ERR_REASON="$(head -n 1 "${JOURNAL_ERR_FILE:-/dev/null}" 2>/dev/null | strip_ctl || true)"
        [ "$Q_NC" -eq 1 ] && JOURNAL_ERR_REASON="NOT CHECKABLE: journalctl ${Q_REASON}"
        printf "  %s⚠%s  Journal unavailable — error status unknown (%s)\n" \
            "$YELLOW" "$R" "${JOURNAL_ERR_REASON:-journalctl failed or no temp file}"
        WARNINGS=$((WARNINGS+1))
    else
        RAW_COUNT="$(grep -c '' <<< "$RAW_SYS_ERRORS")"
        SYS_ERRORS="$(strip_ctl <<< "$RAW_SYS_ERRORS" \
        | grep -v '^-- ' \
        | grep -v 'systemd-gpt-auto-generator' \
        | grep -v 'smartd\[' \
        | grep -v 'unifi\[.*\]: user: unifi' \
        | grep -v 'unifi\[.*\]: data:' \
        | grep -v 'unifi\[.*\]: tmpfs:' \
        | grep -v 'unifi\[.*\]: Warning: Could not mount tmpfs' \
        | grep -v 'pre-start\[.*\]: createuser: error: creation of new role failed: ERROR: *role "unifi-core" already exists' \
        | grep -v 'unifi\[.*\]: Skipping load-environment' \
        | grep -v 'unifi\[.*\]: init-uos complete' \
        || true)"

    # '|| true' (not '|| echo 0') keeps grep -c from printing a second 0 on no match.
    SYS_ERROR_COUNT="$(grep -c '[^[:space:]]' <<< "$SYS_ERRORS" || true)"

    if [ "${SYS_ERROR_COUNT:-0}" -eq 0 ]; then
        printf "  %s✔%s  No error-level journal entries in the last 15 minutes\n" "$GREEN" "$R"
    else
        # The cap applies to the raw read, before the noise filter.
        if [ "$RAW_COUNT" -ge "$JOURNAL_MAX_LINES" ]; then
            printf "  %s⚠%s  %sat least %d error-level entries analysed:%s\n\n" \
                "$YELLOW" "$R" "$YELLOW" "$SYS_ERROR_COUNT" "$R"
        else
            printf "  %s⚠%s  %s%d error-level entries:%s\n\n" \
                "$YELLOW" "$R" "$YELLOW" "$SYS_ERROR_COUNT" "$R"
        fi
        WARNINGS=$((WARNINGS+1))

        head -50 <<< "$SYS_ERRORS" | while IFS= read -r line; do
            printf "  %s   │ %s%s\n" "$DIM" "$line" "$R"
        done
        if [ "$RAW_COUNT" -ge "$JOURNAL_MAX_LINES" ]; then
            # Reading was capped, so the true total is unknown — do not claim one.
            printf \
                "\n  %s   … at least %d (journal read capped at %d lines). Full view: journalctl -p err --since '15 min ago' --no-pager%s\n" \
                "$GRAY" "$SYS_ERROR_COUNT" "$JOURNAL_MAX_LINES" "$R"
        elif [ "$SYS_ERROR_COUNT" -gt 50 ]; then
            printf \
                "\n  %s   … %d total. Full view: journalctl -p err --since '15 min ago' --no-pager%s\n" \
                "$GRAY" "$SYS_ERROR_COUNT" "$R"
        fi

        printf '\n'
        # Crash-loop: the unit is the token before "Scheduled restart job".
        LOOP_SVCS="$(sed -nE 's/.*[[:space:]]([^[:space:]]+\.service): Scheduled restart job, restart counter is at.*/\1/p' \
            <<< "$SYS_ERRORS" | sort -u)"
        while IFS= read -r loop_svc; do
            [ -n "$loop_svc" ] || continue
            # -F: the unit name is parsed out of log text and must stay literal.
            LOOP_N="$(grep -F "${loop_svc}: Scheduled restart job" <<< "$SYS_ERRORS" \
                | grep -oE 'restart counter is at [0-9]+' \
                | grep -oE '[0-9]+' | tail -1 || true)"
            printf "  %s   💡 Crash loop: %s has restarted %sx%s\n" "$CYAN" "$loop_svc" "${LOOP_N:-?}" "$R"
        done <<< "$LOOP_SVCS"
        grep -qiE "$OOM_REGEX" <<< "$SYS_ERRORS" \
            && printf "  %s   💡 OOM kill detected — raise container memory limit.%s\n" "$CYAN" "$R"
        grep -qiE 'status=6/ABRT' <<< "$SYS_ERRORS" \
            && printf "  %s   💡 SIGABRT detected — assertion failure or Erlang crash.%s\n" "$CYAN" "$R"
        grep -qiE 'permission denied|EACCES' <<< "$SYS_ERRORS" \
            && printf "  %s   💡 Permission denied — check volume ownership.%s\n" "$CYAN" "$R"
        grep -qiE 'bind\(\) failed|Address already in use|EADDRINUSE' <<< "$SYS_ERRORS" \
            && printf "  %s   💡 Port conflict inside container — check: ss -tlnp%s\n" "$CYAN" "$R"
        grep -qiE 'connection refused|ECONNREFUSED' <<< "$SYS_ERRORS" \
            && printf "  %s   💡 Connection refused — dependency service may not be ready.%s\n" "$CYAN" "$R"
    fi
    fi
fi

# ===========================================================================
# SUMMARY
# ===========================================================================
printf '\n%s  ════════════════════════════════════════════════════════%s\n' "$GRAY" "$R"
printf '  %sFailures  :%s ' "$GRAY" "$R"
[ "$ISSUES"   -eq 0 ] && printf '%s%s%d%s\n' "$GREEN"  "$BOLD" "$ISSUES"   "$R" \
                       || printf '%s%s%d%s\n' "$RED"    "$BOLD" "$ISSUES"   "$R"
printf '  %sWarnings  :%s ' "$GRAY" "$R"
[ "$WARNINGS" -eq 0 ] && printf '%s%s%d%s\n' "$GREEN"  "$BOLD" "$WARNINGS" "$R" \
                       || printf '%s%s%d%s\n' "$YELLOW" "$BOLD" "$WARNINGS" "$R"
printf '%s  ════════════════════════════════════════════════════════%s\n' "$GRAY" "$R"

if   [ "$ISSUES" -eq 0 ] && [ "$WARNINGS" -eq 0 ]; then
    printf '\n  %s%s✔  All checks passed.%s\n\n' "$GREEN" "$BOLD" "$R"
    exit 0
elif [ "$ISSUES" -eq 0 ]; then
    printf '\n  %s%s⚠  %d warning(s) — no hard failures.%s\n' "$YELLOW" "$BOLD" "$WARNINGS" "$R"
    printf '  %s   Review warnings above.%s\n\n' "$DIM" "$R"
    exit 1
else
    printf '\n  %s%s✖  %d failure(s), %d warning(s).%s\n' "$RED" "$BOLD" "$ISSUES" "$WARNINGS" "$R"
    printf '  %s   Follow the 💡 hints above.%s\n' "$DIM" "$R"
    printf '  %s   Report: https://github.com/Gill-Bates/unifi-os-server/issues%s\n\n' "$CYAN" "$R"
    exit 1
fi
