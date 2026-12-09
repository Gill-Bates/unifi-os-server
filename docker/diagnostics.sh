#!/bin/bash
# =============================================================================
#  diagnostics — UniFi OS Server Diagnostic Tool
#
#  ⚠  COMMUNITY PROJECT — NOT affiliated with Ubiquiti Inc.
#     UniFi® and Ubiquiti® are registered trademarks of Ubiquiti Inc.
#     This tool is maintained by Gill-Bates:
#     https://github.com/Gill-Bates/unifi-os-server
#
#  Run with: docker exec -it <container> diagnostics   (see --help)
# =============================================================================
set -uo pipefail

SPEC_RAM_MB=2048     # official minimum, https://help.ui.com/hc/en-us/articles/34210126298775
SPEC_DISK_MB=10240   # free space at install time; CRIT_DISK_MB is the runtime floor
RESTART_WARN_N=5     # a unit with at least this many restarts is reported as unstable
OOM_REGEX='oom-kill|oom_reaper|Out of memory: (Kill|Killed) process|A process of this unit has been killed by the OOM killer'

ENV_NOTES=()
ISSUES=0
WARNINGS=0
JOURNAL_ERR_FILE=""
TABLE_ROWS=()    # "STATUS|CATEGORY|LABEL|NOTE"
DETAIL_LINES=()  # "row-index|text", flushed under their row by render_table
ROOT_PREFIX=""
Q_OUT=""; Q_RC=0; Q_NC=0; Q_REASON=""
SYSTEMD_OK=1; SYSTEMD_REASON=""
PG_MAJOR=""; PG_UNIT=""

usage() {
    cat <<'USAGE'
usage: diagnostics [-h|--help]

Checks resources, services, databases, listeners, volumes and configuration
of a UniFi OS Server container. Run it as: docker exec -it <container> diagnostics

Exit codes: 0 all checks passed, 1 failures or warnings, 2 required tools
missing, 64 unknown argument.

Colour priority (highest first):
  NO_COLOR (non-empty)  never colour
  FORCE_COLOR=1         colour, also without a terminal and with TERM=dumb
  terminal on stdout    colour, unless TERM=dumb
  otherwise             no colour

Environment (invalid values fall back to the default and raise a warning):
  DIAGNOSTICS_WARN_RAM_MB, DIAGNOSTICS_CRIT_DISK_MB   thresholds in MB
  DIAGNOSTICS_JOURNAL_MAX_LINES                       cap for the error journal read
  DIAGNOSTICS_QUERY_TIMEOUT, DIAGNOSTICS_TIME_BUDGET  seconds per query / for the whole run
  DIAGNOSTICS_DATA_DIR                                directory checked for free space
  DIAGNOSTICS_ROOT                                    test hook, empty in normal use: prefixes
                                                      /proc, /sys, /data ... and also selects the
                                                      ubnt-tools and psql binaries under the prefix
USAGE
}

# Removes terminal control characters from text taken from logs and files;
# tab and newline survive, UTF-8 text is untouched.
strip_ctl() { LC_ALL=C tr -d '\000-\010\013-\037\177'; }

# True for an absolute path without control characters.
is_abs_path() { [ "${#1}" -le 4096 ] && [[ "$1" =~ ^/[^[:cntrl:]]*$ ]]; }

parse_arguments() {
    local arg
    for arg in "$@"; do
        case "$arg" in
            -h|--help) usage; exit 0 ;;
            *)
                printf 'diagnostics: unknown argument: %s\n' "$(printf '%.40s' "$arg" | strip_ctl)" >&2
                usage >&2
                exit 64 ;;
        esac
    done
}

initialize_output() {
    local color=0
    if [ -n "${NO_COLOR:-}" ]; then color=0
    elif [ "${FORCE_COLOR:-}" = "1" ]; then color=1
    elif [ -t 1 ] && [ "${TERM:-}" != "dumb" ]; then color=1
    fi
    if [ "$color" -eq 1 ]; then
        R=$'\033[0m';     BOLD=$'\033[1m';  DIM=$'\033[2m'
        BLUE=$'\033[38;5;33m';  CYAN=$'\033[38;5;45m';  GREEN=$'\033[38;5;35m'
        YELLOW=$'\033[38;5;214m'; RED=$'\033[38;5;196m'; GRAY=$'\033[38;5;244m'
        WHITE=$'\033[97m'
    else
        R="" BOLD="" DIM="" BLUE="" CYAN="" GREEN="" YELLOW="" RED="" GRAY="" WHITE=""
    fi
}

# num_env <var> <default> <min> <max>: reads DIAGNOSTICS_<var>; an invalid value is
# replaced by the default and reported as a warning row (ENV_NOTES).
num_env() {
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

load_config() {
    local root="${DIAGNOSTICS_ROOT:-}"
    if [ -n "$root" ] && ! is_abs_path "$root"; then
        ENV_NOTES+=("DIAGNOSTICS_ROOT|invalid value (expected an absolute path without control characters) — using the real root")
        root=""
    fi
    ROOT_PREFIX="${root%/}"

    num_env WARN_RAM_MB 3072 1 4194304
    num_env CRIT_DISK_MB 2048 1 4194304
    # A crash-looping unit can fill the journal faster than it is summarised and the block
    # is held in a shell variable, so the read is capped.
    num_env JOURNAL_MAX_LINES 5000 1 1000000
    # The budget keeps the run under the 120 s outer timeout of build.sh.
    num_env QUERY_TIMEOUT 5 1 60
    num_env TIME_BUDGET 90 1 110
    LONG_TIMEOUT=$(( QUERY_TIMEOUT * 3 ))
}

# The coreutils entries are Essential packages of the image base, so they only fail on a
# broken image; hostname, uptime, dpkg and mktemp stay optional (graceful degradation).
check_dependencies() {
    local tool missing=()
    for tool in systemctl journalctl ss mountpoint df awk grep sed runuser timeout \
                cat head tail tr sort rm date uname; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    [ ${#missing[@]} -eq 0 ] && return 0
    printf '%s%s✖  Missing required tools: %s%s\n' "$RED" "$BOLD" "${missing[*]}" "$R"
    printf '   Report this with your architecture (%s) at:\n' "$(uname -m)"
    printf '   https://github.com/Gill-Bates/unifi-os-server/issues\n'
    exit 2
}

row_ok()   { TABLE_ROWS+=( "OK|${_CAT}|${1}|${2:-}" ); }
row_warn() { TABLE_ROWS+=( "WARN|${_CAT}|${1}|${2:-}" ); WARNINGS=$((WARNINGS+1)); }
row_fail() { TABLE_ROWS+=( "FAIL|${_CAT}|${1}|${2:-}" ); ISSUES=$((ISSUES+1)); }
row_info() { TABLE_ROWS+=( "INFO|${_CAT}|${1}|${2:-}" ); }

# Detail lines attach to the last table row.
detail_line() { DETAIL_LINES+=( "${#TABLE_ROWS[@]}|   ${1}" ); }
hint_line()   { DETAIL_LINES+=( "${#TABLE_ROWS[@]}|💡 ${1}" ); }
log_line()    { DETAIL_LINES+=( "${#TABLE_ROWS[@]}|   │ ${1}" ); }

# A check that could not be carried out is a warning, never a finding about the system.
row_nc() { row_warn "$1" "NOT CHECKABLE — ${2}"; }

# q <cmd...> — bounded query; sets Q_OUT, Q_RC, Q_REASON and Q_NC=1 when it could not run
# (timeout, rc >= 125, exhausted budget). QT overrides the limit, QERR keeps stderr.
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

# unit_probe <svc> — sets UNIT_STATUS to found, missing or nc (reason in Q_REASON) and,
# for a found unit, UNIT_STATE to the is-active output.
unit_probe() {
    UNIT_STATE=""
    sctl cat "${1}.service"
    if   [ "$Q_NC" -eq 1 ]; then UNIT_STATUS=nc; return 0
    elif [ "$Q_RC" -ne 0 ]; then UNIT_STATUS=missing; return 0
    fi
    UNIT_STATUS=found
    sctl is-active "$1"
    if [ "$Q_NC" -eq 1 ]; then UNIT_STATUS=nc; else UNIT_STATE="$Q_OUT"; fi
}

# unit_restarts <svc> — sets RESTART_N (0 when unreadable) and RESTART_NC to a reason or "".
unit_restarts() {
    RESTART_N=0; RESTART_NC=""
    sctl show "$1" -p NRestarts --value
    if [ "$Q_NC" -eq 1 ]; then RESTART_NC="$Q_REASON"
    elif [[ "$Q_OUT" =~ ^[0-9]+$ ]]; then RESTART_N="$Q_OUT"
    fi
}

# Prints the collected rows as a table with their detail lines underneath, then resets.
render_table() {
    local section_title="$1" i lbl note w_label=5 w_note=4 dashes
    printf '\n%s%s▶ %s%s\n' "$BLUE" "$BOLD" "$section_title" "$R"

    for i in "${!TABLE_ROWS[@]}"; do
        IFS='|' read -r _ _ lbl note <<< "${TABLE_ROWS[$i]}"
        [ "${#lbl}" -gt "$w_label" ] && w_label=${#lbl}
        [ "${#note}" -gt "$w_note" ] && w_note=${#note}
    done

    printf -v dashes '%*s' $((w_label + w_note + 10)) ''
    dashes="${dashes// /-}"

    printf '%s  %-3s  %-*s  %s%s\n' "$GRAY" "   " "$w_label" "Check" "Info" "$R"
    printf '%s  %s%s\n' "$GRAY" "$dashes" "$R"

    local status icon color note_display dl dl_idx dl_text
    for i in "${!TABLE_ROWS[@]}"; do
        IFS='|' read -r status _ lbl note <<< "${TABLE_ROWS[$i]}"
        note_display="$(printf '%s' "$note" | strip_ctl)"
        case "$status" in
            OK)   icon="✔"; color="$GREEN"  ;;
            WARN) icon="⚠"; color="$YELLOW" ;;
            FAIL) icon="✖"; color="$RED"    ;;
            INFO) icon="·"; color="$GRAY"   ;;
        esac
        printf '  %s%s%s  %-*s  %s%s%s\n' "$color" "$icon" "$R" "$w_label" "$lbl" "$DIM" "$note_display" "$R"

        for dl in "${DETAIL_LINES[@]+"${DETAIL_LINES[@]}"}"; do
            IFS='|' read -r dl_idx dl_text <<< "$dl"
            if [ "$dl_idx" -eq $(( i + 1 )) ]; then
                printf '  %s     %s%s\n' "$CYAN" "$(printf '%s' "$dl_text" | strip_ctl)" "$R"
            fi
        done
    done
    printf '%s  %s%s\n' "$GRAY" "$dashes" "$R"

    TABLE_ROWS=()
    DETAIL_LINES=()
}

# analyze_journal <svc> — adds the journal tail and a hint to the last row. The first
# matching signature wins; hints name an observation, a possible cause and a next step.
analyze_journal() {
    local svc="$1" log line rc
    q journalctl -u "$svc" -n 40 --no-pager --output=short-iso
    if [ "$Q_NC" -eq 1 ]; then detail_line "Journal NOT CHECKABLE for ${svc} (${Q_REASON})."; return 0; fi
    log="$Q_OUT"
    if [ -z "$log" ]; then detail_line "No journal data for ${svc}."; return 0; fi

    detail_line "Last journal entries:"
    # Process substitution keeps the loop in the main shell, so log_line can append.
    while IFS= read -r line; do
        log_line "$line"
    done < <(printf '%s\n' "$log" | tail -15)

    if   grep -qE 'status=6/ABRT' <<< "$log"; then
        hint_line "Seen: SIGABRT (status=6), the service aborted; the signal does not show why."
        hint_line "Next: read the journal above. Do not delete service state; if recovery needs"
        hint_line "it, follow that service's procedure on a backed-up copy."
    elif grep -qE 'status=11/SEGV' <<< "$log"; then
        hint_line "Seen: SIGSEGV (status=11), an invalid memory access."
        hint_line "Next: check for a newer upstream UniFi OS release."
    elif grep -qiE "$OOM_REGEX" <<< "$log"; then
        hint_line "Seen: OOM-kill messages. Possible cause: the container memory limit is too low."
        hint_line "Next: run 'docker stats', then review the memory limit in docker-compose.yaml."
    elif grep -qiE 'epmd|erlang|beam\.smp' <<< "$log"; then
        # The signature does not prove stale state, so no deletion is advised first.
        if [ "$svc" = "rabbitmq-server" ]; then
            hint_line "RabbitMQ/Erlang crash — the signature alone does not show the cause."
            hint_line "Read the concrete RabbitMQ error above; check free disk space and the"
            hint_line "ownership of /var/lib/rabbitmq before changing anything."
            hint_line "Manual escalation only, if mnesia state is the proven cause: stop the service,"
            hint_line "back up /var/lib/rabbitmq/mnesia (cp -a) and keep it so it can be restored."
        else
            hint_line "Seen: Erlang/BEAM crash in ${svc}. Next: read the service log for the error."
        fi
    elif grep -qiE 'permission denied|EACCES' <<< "$log"; then
        hint_line "Seen: permission denied. Possible cause: volume ownership."
        hint_line "Next: docker exec <container> ls -la /var/lib/ /data/"
    elif grep -qiE 'bind\(\) failed|Address already in use|EADDRINUSE' <<< "$log"; then
        hint_line "Seen: bind failure. Possible cause: another process holds the socket."
        hint_line "Next: docker exec <container> ss -tlnp"
    elif grep -qiE 'connection refused|could not connect to server|ECONNREFUSED' <<< "$log"; then
        hint_line "Seen: connection refused. Possible cause: a database is not running."
        hint_line "Next: systemctl status 'postgresql@*' unifi-mongodb mongodb"
    elif grep -qiE 'certificate.*error|tls handshake|ssl.*error|x509' <<< "$log"; then
        hint_line "Seen: TLS/certificate error. Next: check the cert files in"
        hint_line "/etc/rabbitmq/ssl/  and  /data/unifi-core/config/http/"
    fi

    rc="$(grep -oE 'restart counter is at [0-9]+' <<< "$log" | grep -oE '[0-9]+' | tail -1)"
    if [ -n "$rc" ] && [ "$rc" -ge "$RESTART_WARN_N" ]; then
        hint_line "Crash loop: service has restarted ${rc} times."
        hint_line "Possible causes: missing config, port conflict, OOM, or corrupt data."
    fi
}

print_banner() {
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
    printf '  %s────────────────────────────────────────────────────%s\n' "$GRAY" "$R"
    printf '  %sDiagnostics%s  %shttps://github.com/Gill-Bates/unifi-os-server%s\n' "$DIM" "$R" "$CYAN" "$R"
    printf '  %s────────────────────────────────────────────────────%s\n\n' "$GRAY" "$R"
    printf '  %s⚠ This tool is NOT affiliated with Ubiquiti Inc.%s\n' "$GRAY" "$R"
    printf '  %s   UniFi® is a registered trademark of Ubiquiti Inc.%s\n\n' "$GRAY" "$R"
    printf '  %sTimestamp : %s%s%s%s\n' "$GRAY" "$R" "$CYAN" "$(date '+%Y-%m-%dT%H:%M:%S %Z')" "$R"
    printf '  %sContainer : %s%s%s%s\n' "$GRAY" "$R" "$WHITE" "$(hostname 2>/dev/null || echo unknown)" "$R"
    printf '  %sImage     : %s%s%s (%s)%s\n' "$GRAY" "$R" "$WHITE" "${UOS_SERVER_VERSION:-unknown}" "$(uname -m)" "$R"
}

# RAM and disk thresholds follow the official spec (2 GB RAM minimum, 10 GB disk).
diagnose_resources() {
    local note cg_path mem_max host_mem_mb mem_mb mem_src data_dir data_dir_default disk_free_mb
    _CAT="Resources"

    for note in "${ENV_NOTES[@]+"${ENV_NOTES[@]}"}"; do
        row_warn "${note%%|*}" "${note#*|}"
    done

    # The cgroup limit reflects the container; the host total does not.
    cg_path="$(awk -F: '$1=="0"{print $3}' "${ROOT_PREFIX}/proc/self/cgroup" 2>/dev/null)"
    mem_max="$(cat "${ROOT_PREFIX}/sys/fs/cgroup${cg_path}/memory.max" 2>/dev/null || echo 'max')"
    host_mem_mb="$(awk '/^MemTotal:/{print int($2/1024)}' "${ROOT_PREFIX}/proc/meminfo" 2>/dev/null)"
    mem_mb=""
    if [ "$mem_max" = "max" ]; then
        mem_src="host total, no container limit set"
        case "$host_mem_mb" in ''|*[!0-9]*) ;; *) mem_mb="$host_mem_mb" ;; esac
    else
        mem_src="container limit"
        case "$mem_max" in ''|*[!0-9]*) ;; *) mem_mb=$(( mem_max / 1024 / 1024 )) ;; esac
    fi

    if   [ -z "$mem_mb" ]; then
        row_nc "RAM" "memory size unknown (memory.max='${mem_max}', MemTotal='${host_mem_mb}')"
    elif [ "$mem_mb" -lt "$SPEC_RAM_MB" ]; then
        row_fail "RAM" "${mem_mb} MB (${mem_src}) — below official minimum of ${SPEC_RAM_MB} MB"
        hint_line "Increase the container memory limit or add more host RAM."
    elif [ "$mem_mb" -lt "$WARN_RAM_MB" ]; then
        row_warn "RAM" "${mem_mb} MB (${mem_src}) — meets spec minimum, OOM-prone under load"
        hint_line "MongoDB + PostgreSQL + RabbitMQ + JVM often exceed 2 GB. Recommend ≥3 GB."
    else
        row_ok   "RAM" "${mem_mb} MB (${mem_src})"
    fi

    data_dir_default="${ROOT_PREFIX}/var/lib"
    data_dir="${DIAGNOSTICS_DATA_DIR:-$data_dir_default}"
    if ! is_abs_path "$data_dir"; then
        row_warn "DIAGNOSTICS_DATA_DIR" "invalid value (expected an absolute path without control characters, at most 4096 characters) — using default ${data_dir_default}"
        data_dir="$data_dir_default"
    fi
    q df -P -k "$data_dir"
    disk_free_mb=""
    [ "$Q_NC" -eq 1 ] || disk_free_mb="$(awk 'NR==2 && $4 ~ /^[0-9]+$/ {print int($4/1024)}' <<< "$Q_OUT")"
    if   [ -z "$disk_free_mb" ]; then
        row_nc "Disk" "free space on ${data_dir} unknown (df ${Q_REASON:-returned no usable output})"
    elif [ "$disk_free_mb" -lt "$CRIT_DISK_MB" ]; then
        row_fail "Disk" "${disk_free_mb} MB free on ${data_dir} — databases will degrade or stop"
        hint_line "Free disk space immediately. MongoDB and PostgreSQL will corrupt data on full disk."
    elif [ "$disk_free_mb" -lt "$SPEC_DISK_MB" ]; then
        row_warn "Disk" "${disk_free_mb} MB free on ${data_dir} — spec recommends ≥${SPEC_DISK_MB} MB free"
        hint_line "Official spec: at least 10 GB free. Monitor and expand before it runs out."
    else
        row_ok   "Disk" "${disk_free_mb} MB free on ${data_dir}"
    fi

    render_table "System Resources  (spec: ≥2 GB RAM, ≥10 GB disk)"
}

diagnose_system() {
    local pid1
    _CAT="System"

    if [ -f "${ROOT_PREFIX}/sys/fs/cgroup/cgroup.controllers" ]; then
        row_ok  "cgroup v2" "active"
    else
        row_warn "cgroup v2" "not detected"
        hint_line "Ensure Docker host uses cgroup v2 and 'cgroup: host' is set in compose."
    fi

    pid1="$(cat "${ROOT_PREFIX}/proc/1/comm" 2>/dev/null || echo 'unknown')"
    if [ "$pid1" = "systemd" ]; then
        row_ok  "PID 1" "systemd"
    else
        row_fail "PID 1" "${pid1} (systemd expected)"
        hint_line "Container did not start correctly. Check: docker logs <container>"
    fi

    row_ok "Uptime"       "$(uptime -p 2>/dev/null || echo 'n/a')"
    row_ok "Architecture" "$(dpkg --print-architecture 2>/dev/null || uname -m)"

    render_table "System"
}

# check_services <unit:label:tier>... — one rule for every service list. Required units are
# FAIL when missing, inactive or failed; optional ones are INFO when missing or disabled.
check_services() {
    local entry svc rest label tier enabled
    for entry in "$@"; do
        svc="${entry%%:*}"; rest="${entry#*:}"; label="${rest%%:*}"; tier="${rest##*:}"

        unit_probe "$svc"
        if [ "$UNIT_STATUS" = nc ]; then
            # Every later probe fails the same way, so the section gets one row.
            row_nc "Services" "${Q_REASON} — unit states not checked"
            return 0
        elif [ "$UNIT_STATUS" = missing ]; then
            if [ "$tier" = "required" ]; then
                row_fail "$label" "unit not found — image may be incomplete"
            else
                row_info "$label" "not installed (optional)"
            fi
            continue
        fi

        case "$UNIT_STATE" in
            active)
                unit_restarts "$svc"
                if [ -n "$RESTART_NC" ]; then
                    row_nc "$label" "running, restart count unknown (${RESTART_NC})"
                elif [ "$RESTART_N" -ge "$RESTART_WARN_N" ]; then
                    row_warn "$label" "active but restarted ${RESTART_N}x — unstable"
                    analyze_journal "$svc"
                else
                    row_ok "$label" "running"
                fi ;;
            activating) row_warn "$label" "still starting (activating)" ;;
            failed)
                row_fail "$label" "FAILED"
                analyze_journal "$svc" ;;
            inactive)
                sctl is-enabled "$svc"
                if [ "$Q_NC" -eq 1 ]; then enabled=""; else enabled="$Q_OUT"; fi
                if [ "$tier" = "required" ]; then
                    case "$enabled" in
                        enabled)  row_fail "$label" "inactive but enabled — required service is not running" ;;
                        disabled) row_fail "$label" "inactive and disabled — required service is disabled" ;;
                        *)        row_fail "$label" "inactive (enablement: ${enabled:-unknown}) — required service is not running" ;;
                    esac
                    analyze_journal "$svc"
                elif [ "$enabled" = "disabled" ]; then
                    row_info "$label" "inactive (disabled)"
                else
                    row_warn "$label" "inactive but enabled"
                    analyze_journal "$svc"
                fi ;;
            "") row_nc "$label" "service state unknown (systemctl returned no state)" ;;
            *)  row_warn "$label" "unknown state: ${UNIT_STATE}" ;;
        esac
    done
}

diagnose_unifi_services() {
    _CAT="UniFi Services"

    # Probe once: with systemd unreachable every per-unit result would be a false "not found".
    sctl is-system-running
    if [ "$Q_NC" -eq 0 ] && [ "$Q_RC" -ne 0 ] && [[ -z "$Q_OUT" || "$Q_OUT" = offline || "$Q_OUT" = unknown ]]; then
        SYSTEMD_OK=0; SYSTEMD_REASON="systemctl cannot reach systemd (exit ${Q_RC})"
    fi

    check_services \
        "unifi-core:UniFi Core:required" \
        "unifi:UniFi Network:required" \
        "ulp-go:ULP / Protect:optional" \
        "uid-agent:Identity Agent:optional" \
        "ucs-agent:Credential Server Agent:optional" \
        "unifi-directory:UniFi Directory:optional" \
        "unifi-credential-server:Credential Server:optional"

    render_table "UniFi Services"
}

# Same selection as select_pg_major in uos-entrypoint.sh, kept identical (checked by
# tests/diagnostics-regression.sh); not sourced because the entrypoint runs startup logic on load.
select_pg_major() {
    local root="$1" path major start
    local -a installed=() clusters=() usable=() configured=() unifi=()
    for path in "$root"/usr/lib/postgresql/*/bin/postgres; do
        [ -x "$path" ] || continue
        path="${path#"$root"/usr/lib/postgresql/}"
        installed+=("${path%%/*}")
    done
    for path in "$root"/var/lib/postgresql/*/main/PG_VERSION; do
        [ -f "$path" ] || continue
        major="${path#"$root"/var/lib/postgresql/}"
        major="${major%%/*}"
        if [ "$(tr -d '[:space:]' < "$path")" != "$major" ]; then
            printf '%s\n' "PG_VERSION in ${path%/PG_VERSION} does not match its directory major $major"
            return 1
        fi
        clusters+=("$major")
        if [ -x "$root/usr/lib/postgresql/$major/bin/postgres" ]; then
            usable+=("$major")
        fi
    done
    if [ "${#clusters[@]}" -gt 0 ]; then
        if [ "${#usable[@]}" -eq 1 ]; then
            printf '%s\n' "${usable[0]}"
            return 0
        fi
        if [ "${#usable[@]}" -eq 0 ]; then
            printf '%s\n' "Existing PostgreSQL cluster(s) ${clusters[*]} but installed binaries are ${installed[*]:-none}; upgrade manually (pg_upgrade or dump/restore) first"
        else
            printf '%s\n' "Several PostgreSQL clusters with installed binaries (${usable[*]}); remove the unused one"
        fi
        return 1
    fi
    if [ "${#installed[@]}" -eq 1 ]; then
        printf '%s\n' "${installed[0]}"
        return 0
    fi
    # Debian's postgresql-common starts every cluster under /etc/postgresql whose start.conf is auto.
    for major in ${installed[@]+"${installed[@]}"}; do
        [ -f "$root/etc/postgresql/$major/main/postgresql.conf" ] || continue
        start="auto"
        if [ -f "$root/etc/postgresql/$major/main/start.conf" ]; then
            start="$(sed -n '/^[[:space:]]*#/d; /^[[:space:]]*$/d; s/^[[:space:]]*\([a-z]*\).*/\1/p; q' \
                "$root/etc/postgresql/$major/main/start.conf")"
        fi
        if [ "$start" = "auto" ]; then
            configured+=("$major")
        fi
    done
    if [ "${#configured[@]}" -eq 1 ]; then
        printf '%s\n' "${configured[0]}"
        return 0
    fi
    # UniFi ships no /etc/postgresql; its pg-cluster-setup creates the cluster from this file.
    for major in ${installed[@]+"${installed[@]}"}; do
        [ -f "$root/etc/default/postgresql/$major-main" ] || continue
        unifi+=("$major")
    done
    if [ "${#unifi[@]}" -eq 1 ]; then
        printf '%s\n' "${unifi[0]}"
        return 0
    fi
    printf '%s\n' "Cannot choose a PostgreSQL major: installed ${installed[*]:-none}, auto-start clusters in /etc/postgresql ${configured[*]:-none}, UniFi cluster defaults in /etc/default/postgresql ${unifi[*]:-none}"
    return 1
}

diagnose_supporting_services() {
    local -a services=()
    _CAT="Supporting Services"

    if PG_MAJOR="$(select_pg_major "$ROOT_PREFIX")"; then
        PG_UNIT="postgresql@${PG_MAJOR}-main"
        services+=("${PG_UNIT}:PostgreSQL:required")
    else
        row_warn "PostgreSQL" "version not determinable (${PG_MAJOR}) — checks skipped"
        PG_MAJOR=""
    fi
    # Prefer UniFi's own unifi-mongodb unit when present (6.0.24 masks mongodb.service).
    local mongo_unit="mongodb"
    unit_probe unifi-mongodb
    if [ "$UNIT_STATUS" = "found" ]; then mongo_unit="unifi-mongodb"; fi
    services+=(
        "${mongo_unit}:MongoDB:required"
        "rabbitmq-server:RabbitMQ:required"
        "nginx:nginx:required"
    )
    check_services "${services[@]}"

    render_table "Supporting Services"
}

diagnose_postgresql() {
    local pg_bin pg_data pg_dbs db hint_done=0
    _CAT="PostgreSQL"
    pg_bin="${ROOT_PREFIX}/usr/lib/postgresql/${PG_MAJOR}/bin"
    pg_data="${ROOT_PREFIX}/var/lib/postgresql/${PG_MAJOR}/main"

    if [ -z "$PG_MAJOR" ]; then
        row_warn "Databases" "PostgreSQL version not determinable — database checks not executable"
    elif [ ! -f "${pg_data}/PG_VERSION" ]; then
        row_fail "Cluster" "not initialized — ${pg_data}/PG_VERSION missing"
        hint_line "Preseed step may have failed. Check: docker logs <container>"
    elif sctl is-active --quiet "$PG_UNIT"; [ "$Q_NC" -eq 1 ]; then
        row_nc "Databases" "PostgreSQL state unknown (${Q_REASON}) — database checks not executable"
    elif [ "$Q_RC" -ne 0 ]; then
        row_warn "Databases" "PostgreSQL not running — skipped"
    else
        # Exit status and result are judged apart: only a successful query can prove a
        # database absent, a failed or hung psql is "not checkable".
        QT="$LONG_TIMEOUT" q runuser -u postgres -- "${pg_bin}/psql" -tAc "SELECT datname FROM pg_database"
        if [ "$Q_NC" -eq 1 ] || [ "$Q_RC" -ne 0 ]; then
            row_nc "Databases" "psql query failed (${Q_REASON}) — database presence unknown"
        else
            pg_dbs="$Q_OUT"
            # Not a mirror of db_configs in uos-entrypoint.sh: services create their own
            # databases, and unifi-credential-server is not shipped. uid belongs to
            # uid-agent, which UniFi OS 6.0.24 no longer ships.
            local -a required_dbs=("ulp-go" "ulp-go-syslog")
            unit_probe uid-agent
            if [ "$UNIT_STATUS" != "missing" ]; then required_dbs+=("uid"); fi
            required_dbs+=("ucs-agent" "unifi-directory" "unifi-identity-update")
            for db in "${required_dbs[@]}"; do
                if grep -qxF -- "$db" <<< "$pg_dbs"; then
                    row_ok  "$db" "present"
                else
                    row_fail "$db" "MISSING"
                    if [ "$hint_done" -eq 0 ]; then
                        hint_line "Missing databases cause service failures. Restart container to re-trigger preseed."
                        hint_done=1
                    fi
                fi
            done
        fi
    fi

    render_table "PostgreSQL Databases"
}

# A green result only shows that the container listens; host firewall rules and compose
# "ports:" mappings are outside its view.
diagnose_listeners() {
    local entry proto port label
    local -a port_list=(
        "tcp:443:Web UI / HTTPS (host→11443)"
        "tcp:8080:Device Inform"
        "tcp:8443:UniFi Network API"
        "udp:3478:STUN — device adoption"
        "udp:10003:Device discovery"
    )
    _CAT="Listeners"

    q ss -tulnH
    if [ "$Q_NC" -eq 1 ] || [ "$Q_RC" -ne 0 ]; then
        row_nc "Listeners" "ss failed (${Q_REASON}) — listening ports unknown"
    else
        for entry in "${port_list[@]}"; do
            IFS=':' read -r proto port label <<< "$entry"
            # Column 5 of 'ss -tulnH' is the local address; other columns hold queue sizes.
            if awk -v p="$proto" -v n="$port" '$1==p { a=$5; sub(/.*:/, "", a); if (a==n) f=1 } END { exit !f }' <<< "$Q_OUT"; then
                row_ok  "${port}/${proto}" "${label}"
            else
                row_fail "${port}/${proto}" "NOT listening — ${label}"
                hint_line "Check which service owns this port and review its journal."
                hint_line "If listening: verify host firewall and 'ports:' mapping in docker-compose.yaml."
            fi
        done
    fi

    render_table "Network Listeners"
}

# Every path is a required volume of docker-compose.yaml; none is optional.
diagnose_volumes() {
    local entry mnt label avail_kb avail_mb
    local -a volume_list=(
        "/persistent:Persistent config"
        "/var/log:Log files"
        "/data:Application data"
        "/srv:Srv data"
        "/var/lib/unifi:UniFi data"
        "/var/lib/postgresql:PostgreSQL data"
        "/var/lib/mongodb:MongoDB data"
        "/etc/rabbitmq/ssl:RabbitMQ SSL certs"
    )
    _CAT="Volumes"

    for entry in "${volume_list[@]}"; do
        mnt="${ROOT_PREFIX}${entry%%:*}"; label="${entry#*:}"

        # The 6.0.24 image ships no /var/lib/unifi, yet the entrypoint writes system.properties
        # there; absence is a warning, since a missing mount is still worth showing.
        if ! [ -d "$mnt" ] && [ "${entry%%:*}" = "/var/lib/unifi" ]; then
            row_warn "$label" "directory absent: ${mnt}; created when UOS_SYSTEM_IP is set"
            hint_line "Add a volume mount for '${mnt}' in docker-compose.yaml."
            continue
        fi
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
            avail_kb=""
            [ "$Q_NC" -eq 1 ] || avail_kb="$(tail -1 <<< "$Q_OUT" | tr -d ' ')"
            # No output, a header only or a failed df is not a reading: never report it as 0 MB free.
            if ! [[ "$avail_kb" =~ ^[0-9]+$ ]]; then
                row_nc "$label" "free space not determinable (${Q_REASON:-df returned no number}: ${mnt})"
                continue
            fi
            avail_mb=$(( avail_kb / 1024 ))
            if   [ "$avail_mb" -lt "$CRIT_DISK_MB" ]; then
                row_fail "$label" "CRITICAL: ${avail_mb} MB free (${mnt})"
                hint_line "Disk critically low — services may crash or corrupt data."
            elif [ "$avail_mb" -lt "$SPEC_DISK_MB" ]; then
                row_warn "$label" "${avail_mb} MB free (${mnt}) — spec recommends >= ${SPEC_DISK_MB} MB"
            else
                row_ok   "$label" "${avail_mb} MB free (${mnt})"
            fi
        else
            row_warn "$label" "not bind-mounted — data lost when container is recreated"
            hint_line "Add a volume mount for '${mnt}' in docker-compose.yaml."
        fi
    done

    render_table "Bind-Mounts & Volume Paths"
}

diagnose_configuration() {
    local uuid entry label file ubnt_tools console_model sysprops system_ip
    local -a system_ips
    _CAT="Config"

    if [ -f "${ROOT_PREFIX}/data/uos_uuid" ]; then
        # /data is a user-supplied bind mount: read a bounded amount (a UUID has 36 characters).
        uuid="$(head -c 128 "${ROOT_PREFIX}/data/uos_uuid" 2>/dev/null)"
        # The entrypoint sets version nibble 5; versions 1-5 stay valid if the upstream generator changes.
        if printf '%s' "$uuid" | grep -Eq \
            '^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[1-5][0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}$'; then
            row_ok  "UOS UUID" "$uuid"
        else
            row_fail "UOS UUID" "invalid format: ${uuid}"
        fi
    else
        row_fail "UOS UUID" "missing"
        hint_line "Generated on first boot. Check: docker logs <container>"
    fi

    for entry in "Version file:/usr/lib/version" "Platform:/usr/lib/platform"; do
        label="${entry%%:*}"; file="${ROOT_PREFIX}${entry#*:}"
        if [ -f "$file" ]; then row_ok "$label" "$(cat "$file")"; else row_fail "$label" "missing"; fi
    done

    # unifi-core crash-loops with "Unsupported console model" when this cannot be resolved.
    # The outcome of ubnt-tools is probed because the files it reads changed between releases.
    ubnt_tools="${ROOT_PREFIX}/sbin/ubnt-tools"
    if [ -x "$ubnt_tools" ]; then
        QT="$LONG_TIMEOUT" q "$ubnt_tools" id
        console_model=""
        [ "$Q_NC" -eq 1 ] || console_model="$(awk -F= '$1=="board.shortname"{print $2; exit}' <<< "$Q_OUT")"
        if [ "$Q_NC" -eq 1 ] || [ "$Q_RC" -ne 0 ]; then
            row_nc "Console model" "ubnt-tools id failed (${Q_REASON})"
        elif [ -n "$console_model" ]; then
            row_ok "Console model" "$console_model"
        else
            row_fail "Console model" "unresolved — unifi-core cannot start"
            hint_line "unifi-core aborts with 'Unsupported console model' and crash-loops."
            hint_line "ubnt-tools found no model; inspect /usr/lib/app_model and /usr/lib/product_name."
        fi
    else
        row_info "Console model" "ubnt-tools not present — skipped"
    fi

    sysprops="${ROOT_PREFIX}/var/lib/unifi/system.properties"
    if [ -f "$sysprops" ]; then
        # Bounded read, last definition wins (Java properties semantics).
        mapfile -t system_ips < <(head -c 65536 "$sysprops" 2>/dev/null \
            | sed -nE 's/^system_ip=[[:space:]]*(.*[^[:space:]])?[[:space:]]*$/\1/p')
        system_ip=""
        [ "${#system_ips[@]}" -eq 0 ] || system_ip="${system_ips[${#system_ips[@]}-1]}"
        if [ -z "$system_ip" ]; then
            row_warn "system_ip" "not set in system.properties"
            hint_line "Set UOS_SYSTEM_IP in docker-compose.yaml for device adoption."
        elif ! [[ "$system_ip" =~ ^[A-Za-z0-9._:-]{1,253}$ ]]; then
            row_warn "system_ip" "invalid value in system.properties (${#system_ip} characters, not an IP address or hostname)"
            hint_line "Set UOS_SYSTEM_IP in docker-compose.yaml for device adoption."
        elif [ "${#system_ips[@]}" -gt 1 ]; then
            row_ok  "system_ip" "$system_ip (key defined multiple times, last value used)"
        else
            row_ok  "system_ip" "$system_ip"
        fi
    else
        row_warn "system_ip" "system.properties missing"
        hint_line "Devices cannot adopt without system_ip. Set UOS_SYSTEM_IP in compose."
    fi

    render_table "Configuration"
}

# Prints the hints for the system-wide error block; each signature is checked on its own.
print_error_hints() {
    local errors="$1" loop_svcs loop_svc loop_n
    # The unit is the token before "Scheduled restart job".
    loop_svcs="$(sed -nE 's/.*[[:space:]]([^[:space:]]+\.service): Scheduled restart job, restart counter is at.*/\1/p' \
        <<< "$errors" | sort -u)"
    while IFS= read -r loop_svc; do
        [ -n "$loop_svc" ] || continue
        # -F: the unit name is parsed out of log text and must stay literal.
        loop_n="$(grep -F "${loop_svc}: Scheduled restart job" <<< "$errors" \
            | grep -oE 'restart counter is at [0-9]+' | grep -oE '[0-9]+' | tail -1)"
        printf '  %s   💡 Crash loop: %s has restarted %sx%s\n' "$CYAN" "$loop_svc" "${loop_n:-?}" "$R"
    done <<< "$loop_svcs"
    # Here-strings: grep -q on a pipe would SIGPIPE printf under pipefail on large blocks.
    grep -qiE "$OOM_REGEX" <<< "$errors" \
        && printf '  %s   💡 OOM kill detected — possible cause: container memory limit too low.%s\n' "$CYAN" "$R"
    grep -qiE 'status=6/ABRT' <<< "$errors" \
        && printf '  %s   💡 SIGABRT detected — possible causes: assertion failure or Erlang crash.%s\n' "$CYAN" "$R"
    grep -qiE 'permission denied|EACCES' <<< "$errors" \
        && printf '  %s   💡 Permission denied — possible cause: volume ownership.%s\n' "$CYAN" "$R"
    grep -qiE 'bind\(\) failed|Address already in use|EADDRINUSE' <<< "$errors" \
        && printf '  %s   💡 Port conflict inside container — check: ss -tlnp%s\n' "$CYAN" "$R"
    grep -qiE 'connection refused|ECONNREFUSED' <<< "$errors" \
        && printf '  %s   💡 Connection refused — possible cause: a dependency is not ready.%s\n' "$CYAN" "$R"
    return 0
}

diagnose_recent_errors() {
    local raw_errors raw_count errors count reason line
    printf '\n%s%s▶ Recent Errors %s(last 15 min, all units)%s\n' "$BLUE" "$BOLD" "$DIM" "$R"
    printf '%s  ──────────────────────────────────────────────%s\n' "$GRAY" "$R"

    sctl is-active --quiet systemd-journald
    if [ "$Q_NC" -eq 1 ]; then
        printf '  %s⚠%s  NOT CHECKABLE — journald state unknown (%s)\n' "$YELLOW" "$R" "$Q_REASON"
        WARNINGS=$((WARNINGS+1)); return 0
    elif [ "$Q_RC" -ne 0 ]; then
        printf '  %s⚠%s  journald not running — cannot read error log\n' "$YELLOW" "$R"
        WARNINGS=$((WARNINGS+1)); return 0
    fi

    JOURNAL_ERR_FILE="$(mktemp 2>/dev/null)"
    if [ -n "$JOURNAL_ERR_FILE" ]; then
        QT="$LONG_TIMEOUT" QERR="$JOURNAL_ERR_FILE" q journalctl --since "15 minutes ago" -p err..emerg \
            -n "$JOURNAL_MAX_LINES" --no-pager --output=short-iso
        raw_errors="$Q_OUT"
    fi
    if [ -z "$JOURNAL_ERR_FILE" ] || [ "$Q_NC" -eq 1 ] || [ "$Q_RC" -ne 0 ]; then
        reason="$(head -n 1 "${JOURNAL_ERR_FILE:-/dev/null}" 2>/dev/null | strip_ctl)"
        [ "$Q_NC" -eq 1 ] && reason="NOT CHECKABLE: journalctl ${Q_REASON}"
        printf '  %s⚠%s  Journal unavailable — error status unknown (%s)\n' \
            "$YELLOW" "$R" "${reason:-journalctl failed or no temp file}"
        WARNINGS=$((WARNINGS+1)); return 0
    fi

    raw_count="$(grep -c '' <<< "$raw_errors")"
    errors="$(strip_ctl <<< "$raw_errors" | grep -vE \
        '^-- |systemd-gpt-auto-generator|smartd\[|unifi\[.*\]: (user: unifi|data:|tmpfs:|Warning: Could not mount tmpfs|Skipping load-environment|init-uos complete)|pre-start\[.*\]: createuser: error: creation of new role failed: ERROR: *role "unifi-core" already exists')"
    count="$(grep -c '[^[:space:]]' <<< "$errors")"

    if [ "${count:-0}" -eq 0 ]; then
        printf '  %s✔%s  No unexpected error-level journal entries in the last 15 minutes\n' "$GREEN" "$R"
        return 0
    fi

    # The cap applies to the raw read, before the noise filter.
    if [ "$raw_count" -ge "$JOURNAL_MAX_LINES" ]; then
        printf '  %s⚠%s  %sat least %d error-level entries analysed:%s\n\n' "$YELLOW" "$R" "$YELLOW" "$count" "$R"
    else
        printf '  %s⚠%s  %s%d error-level entries:%s\n\n' "$YELLOW" "$R" "$YELLOW" "$count" "$R"
    fi
    WARNINGS=$((WARNINGS+1))

    head -50 <<< "$errors" | while IFS= read -r line; do
        printf '  %s   │ %s%s\n' "$DIM" "$line" "$R"
    done
    if [ "$raw_count" -ge "$JOURNAL_MAX_LINES" ]; then
        # The read was capped, so the true total is unknown — do not claim one.
        printf '\n  %s   … at least %d (journal read capped at %d lines). Full view: journalctl -p err --since '"'15 min ago'"' --no-pager%s\n' \
            "$GRAY" "$count" "$JOURNAL_MAX_LINES" "$R"
    elif [ "$count" -gt 50 ]; then
        printf '\n  %s   … %d total. Full view: journalctl -p err --since '"'15 min ago'"' --no-pager%s\n' \
            "$GRAY" "$count" "$R"
    fi

    printf '\n'
    print_error_hints "$errors"
}

# Prints the summary and returns the exit code. build.sh parses the "Failures  :" and
# "Warnings  :" lines.
render_summary() {
    printf '\n%s  ════════════════════════════════════════════════════════%s\n' "$GRAY" "$R"
    printf '  %sFailures  :%s ' "$GRAY" "$R"
    if [ "$ISSUES" -eq 0 ]; then printf '%s%s%d%s\n' "$GREEN" "$BOLD" "$ISSUES" "$R"
    else printf '%s%s%d%s\n' "$RED" "$BOLD" "$ISSUES" "$R"; fi
    printf '  %sWarnings  :%s ' "$GRAY" "$R"
    if [ "$WARNINGS" -eq 0 ]; then printf '%s%s%d%s\n' "$GREEN" "$BOLD" "$WARNINGS" "$R"
    else printf '%s%s%d%s\n' "$YELLOW" "$BOLD" "$WARNINGS" "$R"; fi
    printf '%s  ════════════════════════════════════════════════════════%s\n' "$GRAY" "$R"

    if   [ "$ISSUES" -eq 0 ] && [ "$WARNINGS" -eq 0 ]; then
        printf '\n  %s%s✔  All checks passed.%s\n\n' "$GREEN" "$BOLD" "$R"
        return 0
    elif [ "$ISSUES" -eq 0 ]; then
        printf '\n  %s%s⚠  %d warning(s) — no hard failures.%s\n' "$YELLOW" "$BOLD" "$WARNINGS" "$R"
        printf '  %s   Review warnings above.%s\n\n' "$DIM" "$R"
    else
        printf '\n  %s%s✖  %d failure(s), %d warning(s).%s\n' "$RED" "$BOLD" "$ISSUES" "$WARNINGS" "$R"
        printf '  %s   Follow the 💡 hints above.%s\n' "$DIM" "$R"
        printf '  %s   Report: https://github.com/Gill-Bates/unifi-os-server/issues%s\n\n' "$CYAN" "$R"
    fi
    return 1
}

main() {
    parse_arguments "$@"
    initialize_output
    check_dependencies
    load_config

    trap '[ -z "$JOURNAL_ERR_FILE" ] || rm -f -- "$JOURNAL_ERR_FILE"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    print_banner
    diagnose_resources
    diagnose_system
    diagnose_unifi_services
    diagnose_supporting_services
    diagnose_postgresql
    diagnose_listeners
    diagnose_volumes
    diagnose_configuration
    diagnose_recent_errors
    render_summary
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
    exit $?
fi
