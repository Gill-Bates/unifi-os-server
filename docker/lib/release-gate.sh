#!/usr/bin/env bash
#
# docker/lib/release-gate.sh
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

# Release-gate decision helpers, sourced by docker/build.sh and tests/release-gate-regression.sh.
# Defines functions and constants only; it does not call docker and sets no shell options.
# Check lines have the form "CHECK <id> <OK|FAIL|UNKNOWN> <detail>" (see docker/healthcheck.sh).

GATE_CONTAINER_IDS=(systemd network-ready inform-listener https-listener)
# Pseudo check for the healthcheck run itself: exit code, RESULT line and check lines together.
GATE_SUMMARY_ID=healthcheck-result
GATE_HOST_IDS=(web-ui inform-tcp network-api-tcp)
GATE_HTTPS_PORT="${GATE_HTTPS_PORT:-443}"
GATE_INFORM_PORT="${GATE_INFORM_PORT:-8080}"
GATE_NETWORK_API_PORT="${GATE_NETWORK_API_PORT:-8443}"

# gate_parse_checks <output> <id>...: prints "<id>=<state>" for every id. A missing, duplicated
# or malformed check line is UNKNOWN, never OK.
gate_parse_checks() {
    local output="$1" id state lines count
    shift
    for id in "$@"; do
        lines="$(grep -E "^CHECK ${id} " <<<"$output" || true)"
        count=0
        [[ -n "$lines" ]] && count="$(wc -l <<<"$lines")"
        state=UNKNOWN
        if (( count == 1 )); then
            state="$(awk '{print $3}' <<<"$lines")"
            [[ "$state" == OK || "$state" == FAIL || "$state" == UNKNOWN ]] || state=UNKNOWN
        fi
        printf '%s=%s\n' "$id" "$state"
    done
}

# gate_healthcheck_summary <rc> <output>: "OK" only when the healthcheck exited 0, printed exactly
# one RESULT line and it is PASS, and every required container check appears exactly once as OK
# with no FAIL or UNKNOWN line anywhere. Otherwise "<FAIL|UNKNOWN> <reason>": exit 1 with RESULT
# FAIL is FAIL, exit 2 with RESULT UNKNOWN is UNKNOWN, any other code or mismatch is a FAIL.
gate_healthcheck_summary() {
    local rc="$1" output="$2" id count results bad
    if (( rc == 124 )); then
        printf 'UNKNOWN healthcheck timed out\n'; return 0
    fi
    results="$(grep -E '^RESULT( |$)' <<<"$output" || true)"
    count=0
    [[ -n "$results" ]] && count="$(wc -l <<<"$results")"
    if (( count == 0 )); then
        printf 'UNKNOWN no RESULT line (exit %s)\n' "$rc"; return 0
    fi
    if (( count > 1 )); then
        printf 'UNKNOWN %s RESULT lines\n' "$count"; return 0
    fi
    if (( rc != 0 )); then
        case "$rc:$results" in
            1:"RESULT FAIL") printf 'FAIL exit code 1\n' ;;
            2:"RESULT UNKNOWN") printf 'UNKNOWN exit code 2 (RESULT UNKNOWN)\n' ;;
            1:*|2:*) printf 'FAIL exit %s contradicts "%s"\n' "$rc" "$results" ;;
            *) printf 'FAIL exit code %s\n' "$rc" ;;
        esac
        return 0
    fi
    if [[ "$results" != "RESULT PASS" ]]; then
        printf 'FAIL exit 0 but %s\n' "$results"; return 0
    fi
    bad="$(grep -E '^CHECK ' <<<"$output" | grep -vE '^CHECK [^ ]+ OK( |$)' | head -1 || true)"
    if [[ -n "$bad" ]]; then
        printf 'FAIL RESULT PASS contradicts "%s"\n' "${bad:0:80}"; return 0
    fi
    for id in "${GATE_CONTAINER_IDS[@]}"; do
        count="$(grep -cE "^CHECK ${id} " <<<"$output" || true)"
        if (( count != 1 )); then
            printf 'UNKNOWN check %s appears %s times\n' "$id" "$count"; return 0
        fi
    done
    printf 'OK\n'
}

# gate_publish_allowed <push> <skip-validation> <allow-unvalidated>: refuses publishing without
# validation unless the explicit override ALLOW_UNVALIDATED_PUBLISH=true is set.
gate_publish_allowed() {
    [[ "$1" == "true" && "$2" == "true" && "$3" != "true" ]] && return 1
    return 0
}

# gate_result_json <arch> <version> <image-id> <pyz-sha256>: the record of a passed gate, bound to
# one image ID and to the diagnostics archive the image carries.
gate_result_json() {
    jq -n --arg arch "$1" --arg version "$2" --arg image_id "$3" --arg pyz "$4" \
        '{arch: $arch, version: $version, image_id: $image_id, diagnostics_pyz_sha256: $pyz, result: "passed"}'
}

# gate_detail <output> <id>: the detail text of a check line, empty when absent.
gate_detail() {
    { grep -E "^CHECK ${2} " <<<"$1" || true; } | head -1 | cut -d' ' -f4-
}

# gate_decide <id=state>...: prints OPEN only when every required id is present and OK,
# otherwise "CLOSED <first non-OK id>=<state>". Returns 0 for OPEN, 1 for CLOSED.
gate_decide() {
    local required id entry state
    local -A seen=()
    for entry in "$@"; do
        seen["${entry%%=*}"]="${entry#*=}"
    done
    required=("$GATE_SUMMARY_ID" "${GATE_CONTAINER_IDS[@]}" "${GATE_HOST_IDS[@]}")
    for id in "${required[@]}"; do
        state="${seen[$id]:-MISSING}"
        if [[ "$state" != OK ]]; then
            printf 'CLOSED %s=%s\n' "$id" "$state"
            return 1
        fi
    done
    printf 'OPEN\n'
}

# gate_blocking_lines <checks-output> <hc-summary> <id=state>...: one "<id> <state> <detail>" line
# per entry that is not OK, for progress output while the gate is closed. Read-only.
gate_blocking_lines() {
    local checks="$1" hc_summary="$2" entry id detail
    shift 2
    for entry in "$@"; do
        [[ "${entry#*=}" == OK ]] && continue
        id="${entry%%=*}"
        detail="$(gate_detail "$checks" "$id")"
        [[ "$id" == "$GATE_SUMMARY_ID" ]] && detail="${hc_summary#* }"
        printf '%s %s %s\n' "$id" "${entry#*=}" "${detail:-no result}"
    done
}
# gate_host_probes <ip>: CHECK lines for what a user reaches from outside the container.
gate_host_probes() {
    local ip="$1" code rc
    if [[ -z "$ip" ]]; then
        printf 'CHECK web-ui UNKNOWN container address not known\n'
        printf 'CHECK inform-tcp UNKNOWN container address not known\n'
        printf 'CHECK network-api-tcp UNKNOWN container address not known\n'
        return 0
    fi
    rc=0
    code="$(curl -ks --max-time 10 -o /dev/null -w '%{http_code}' "https://${ip}:${GATE_HTTPS_PORT}/" 2>/dev/null)" || rc=$?
    if (( rc != 0 )); then
        printf 'CHECK web-ui UNKNOWN https request failed (curl exit %d)\n' "$rc"
    elif [[ "$code" =~ ^[23][0-9][0-9]$ ]]; then
        printf 'CHECK web-ui OK https answered %s\n' "$code"
    else
        printf 'CHECK web-ui FAIL https answered %s\n' "$code"
    fi
    gate_tcp_probe inform-tcp "$ip" "$GATE_INFORM_PORT"
    gate_tcp_probe network-api-tcp "$ip" "$GATE_NETWORK_API_PORT"
}

gate_tcp_probe() {  # gate_tcp_probe <id> <ip> <port>
    local rc=0
    timeout 5 bash -c 'exec 3<>"/dev/tcp/$0/$1"' "$2" "$3" 2>/dev/null || rc=$?
    case "$rc" in
        0) printf 'CHECK %s OK TCP %s accepts connections\n' "$1" "$3" ;;
        124) printf 'CHECK %s UNKNOWN TCP %s connect timed out\n' "$1" "$3" ;;
        *) printf 'CHECK %s FAIL TCP %s refused or unreachable\n' "$1" "$3" ;;
    esac
}

# gate_python_version_ok <major.minor>: success when it names python3 >= 3.9; empty or garbled
# output (no interpreter, failed exec) is a failure, never a pass.
gate_python_version_ok() {
    local v="$1"
    [[ "$v" =~ ^([0-9]+)\.([0-9]+)$ ]] || return 1
    (( BASH_REMATCH[1] > 3 || (BASH_REMATCH[1] == 3 && BASH_REMATCH[2] >= 9) ))
}

# gate_classify_diagnostics <rc> <output>: "ok <failures> <warnings>" when diagnostics ran
# to completion, "error <reason>" for a technical error. The caller blocks on failures > 0.
# Only the summary block counts: a line "Failures: N" directly followed by "Warnings: N", exactly
# one such pair; lines that merely mention the words are ignored, several pairs are ambiguous.
gate_classify_diagnostics() {
    local rc="$1" output="$2" clean block failures warnings
    if (( rc == 2 )); then
        printf 'error missing-tools\n'; return 0
    fi
    if (( rc != 0 && rc != 1 )); then
        printf 'error exit-%s\n' "$rc"; return 0
    fi
    clean="$(sed -E $'s/\x1b\\[[0-9;]*[A-Za-z]//g' <<<"$output")"
    block="$(awk '
        /^[[:space:]]*Failures[[:space:]]*:/ { f = $0; pending = 1; next }
        pending && /^[[:space:]]*Warnings[[:space:]]*:/ { print f "\n" $0; pending = 0; next }
        { pending = 0 }
    ' <<<"$clean")"
    if [[ -z "$block" ]]; then
        printf 'error no-summary\n'; return 0
    fi
    if (( $(grep -cE '^[[:space:]]*Failures[[:space:]]*:' <<<"$block" || true) != 1 )); then
        printf 'error ambiguous-summary\n'; return 0
    fi
    failures="$(sed -nE 's/^[[:space:]]*Failures[[:space:]]*:[[:space:]]*([0-9]+)[[:space:]]*$/\1/p' <<<"$block")"
    warnings="$(sed -nE 's/^[[:space:]]*Warnings[[:space:]]*:[[:space:]]*([0-9]+)[[:space:]]*$/\1/p' <<<"$block")"
    if [[ ! "$failures" =~ ^[0-9]+$ || ! "$warnings" =~ ^[0-9]+$ ]]; then
        printf 'error unparsable\n'; return 0
    fi
    printf 'ok %s %s\n' "$failures" "$warnings"
}
# gate_detect_data_dirs: "<engine> <path>" lines for database data directories that are active
# right now, plus "server <engine> <pid> <path|unknown>" for every running database server found
# in /proc: a postgres main process (argv0 "postgres", children retitle theirs) and every mongod.
# The directory comes from the server's own arguments (-D, --dbpath, config dbPath), then from
# the PostgreSQL socket lock or mongod.lock naming that pid. No path, unit or cluster name is
# assumed; a server without a resolvable directory is reported as unknown so the verdict closes.
# The test overrides select other roots; build.sh runs this function inside the container.
gate_detect_data_dirs() {
    local proc="${GATE_PROC_ROOT:-/proc}" f pid dir cmdline engine arg prev base cfg
    local pattern real
    local -a patterns roots argv
    local -A lockdir=()
    read -r -a patterns <<<"${GATE_PG_LOCK_GLOBS:-/run/postgresql/.s.PGSQL.*.lock /var/run/postgresql/.s.PGSQL.*.lock}"
    read -r -a roots <<<"${GATE_DATA_SEARCH_ROOTS:-/data /srv /persistent /var/lib}"
    for pattern in "${patterns[@]}"; do
        while IFS= read -r f; do
            [[ -f "$f" ]] || continue
            pid="$(sed -n 1p "$f" | tr -d '[:space:]')"
            dir="$(sed -n 2p "$f")"
            [[ "$pid" =~ ^[0-9]+$ && -n "$dir" ]] && lockdir["$pid"]="$dir"
        done < <(compgen -G "$pattern" || true)
    done
    while IFS= read -r f; do
        [[ -s "$f" ]] || continue
        pid="$(tr -d '[:space:]' <"$f")"
        [[ "$pid" =~ ^[0-9]+$ ]] && lockdir["$pid"]="${f%/*}"
    done < <(find "${roots[@]}" -maxdepth 6 -name mongod.lock 2>/dev/null)
    {
        for cmdline in "$proc"/[0-9]*/cmdline; do
            [[ -r "$cmdline" ]] || continue
            argv=()
            mapfile -d '' -t argv <"$cmdline" 2>/dev/null || true
            (( ${#argv[@]} > 0 )) || continue
            base="${argv[0]##*/}"
            case "$base" in
                postgres) engine=postgresql ;;
                mongod) engine=mongodb ;;
                *) continue ;;
            esac
            pid="${cmdline%/cmdline}"; pid="${pid##*/}"
            dir="" prev=""
            for arg in "${argv[@]:1}"; do
                case "$engine:$prev:$arg" in
                    postgresql:-D:*|mongodb:--dbpath:*) dir="$arg" ;;
                esac
                case "$engine:$arg" in
                    postgresql:-D?*) dir="${arg#-D}" ;;
                    postgresql:--pgdata=*|mongodb:--dbpath=*) dir="${arg#*=}" ;;
                    mongodb:--config=*) cfg="${arg#*=}" ;;
                esac
                [[ "$engine:$prev" == mongodb:--config || "$engine:$prev" == mongodb:-f ]] && cfg="$arg"
                prev="$arg"
            done
            if [[ -z "$dir" && "$engine" == mongodb && -n "${cfg:-}" && -r "$cfg" ]]; then
                dir="$(sed -nE 's/^[[:space:]]*dbPath:[[:space:]]*"?([^"[:space:]]+)"?.*/\1/p' "$cfg" | head -1)"
            fi
            cfg=""
            [[ -n "$dir" ]] || dir="${lockdir[$pid]:-}"
            if [[ -n "$dir" ]]; then
                # UniFi 5.x passes /usr/lib/unifi/data/db, a symlink into a mount; compare the real path.
                real="$(readlink -f -- "$dir" 2>/dev/null || true)"
                [[ -z "$real" ]] || dir="$real"
                printf 'server %s %s %s\n' "$engine" "$pid" "$dir"
                printf '%s %s\n' "$engine" "$dir"
            else
                printf 'server %s %s unknown\n' "$engine" "$pid"
            fi
        done
    } | sort -u
}

# gate_mount_root <path> <mount-target>...: the longest mount target that contains the path.
gate_mount_root() {
    local path="$1" target best=""
    shift
    for target in "$@"; do
        if [[ "$path" == "$target" || "$path" == "$target"/* ]] && (( ${#target} > ${#best} )); then
            best="$target"
        fi
    done
    [[ -n "$best" ]] && printf '%s\n' "$best"
}

# gate_ev_get <evidence> <key>: value of the first "key=value" line.
gate_ev_get() {
    awk -v k="$2" 'index($0, k "=") == 1 {print substr($0, length(k) + 2); exit}' <<<"$1"
}

# gate_persistence_mismatch <before> <after> <token> <mount-target>...: prints the first reason
# the state did not survive the recreate, nothing when it did. Evidence lines are uuid=,
# system_ip=, marker:<path>=, datadir=<engine> <path> and server=<engine> <path|unknown>. Entrypoint log wording and preseed
# markers are not evidence here. Empty evidence is a mismatch, so a failed read cannot pass.
gate_persistence_mismatch() {
    local before="$1" after="$2" token="$3" key b a line path
    shift 3
    local -a markers dirs
    for key in uuid system_ip; do
        b="$(gate_ev_get "$before" "$key")"
        a="$(gate_ev_get "$after" "$key")"
        if [[ -z "$b" ]]; then printf '%s was not recorded before the recreate' "$key"; return 0; fi
        if [[ "$a" != "$b" ]]; then printf '%s changed or vanished (%s -> %s)' "$key" "$b" "${a:-empty}"; return 0; fi
    done
    mapfile -t markers < <(sed -n 's/^marker:\(.*\)=.*/\1/p' <<<"$before")
    if (( ${#markers[@]} < 2 )); then printf 'fewer than two test markers recorded'; return 0; fi
    for path in "${markers[@]}"; do
        [[ "$(gate_ev_get "$before" "marker:$path")" == "$token" ]] \
            || { printf 'marker %s was not written before the recreate' "$path"; return 0; }
        [[ "$(gate_ev_get "$after" "marker:$path")" == "$token" ]] \
            || { printf 'marker %s does not hold the test token after the recreate' "$path"; return 0; }
    done
    if grep -qE '^server=[^ ]+ unknown$' <<<"$before"; then
        printf 'a running database server has no determinable data directory (before the recreate)'; return 0
    fi
    if grep -qE '^server=[^ ]+ unknown$' <<<"$after"; then
        printf 'a running database server has no determinable data directory (after the recreate)'; return 0
    fi
    mapfile -t dirs < <(sed -n 's/^datadir=//p' <<<"$before")
    if (( ${#dirs[@]} == 0 )); then printf 'no active database data directory detected before the recreate'; return 0; fi
    for line in "${dirs[@]}"; do
        path="${line#* }"
        [[ -n "$(gate_mount_root "$path" "$@")" ]] \
            || { printf 'active data directory %s is not on a persistent mount' "$path"; return 0; }
        grep -qxF "datadir=${line}" <<<"$after" \
            || { printf 'active data directory %s is not active after the recreate' "$path"; return 0; }
    done
    # A directory that only became active after the recreate is validated the same way.
    mapfile -t dirs < <(sed -n 's/^datadir=//p' <<<"$after")
    if (( ${#dirs[@]} == 0 )); then printf 'no active database data directory detected after the recreate'; return 0; fi
    for line in "${dirs[@]}"; do
        path="${line#* }"
        [[ -n "$(gate_mount_root "$path" "$@")" ]] \
            || { printf 'data directory %s active after the recreate is not on a persistent mount' "$path"; return 0; }
    done
    return 0
}
# gate_unclean_shutdown <evidence text>: prints the first unclean-shutdown marker found in this
# boot's journal and PostgreSQL log lines, or nothing for a clean stop. Markers are exact phrases:
# the clean-boot line "MongoDB repair not needed" must not match.
GATE_UNCLEAN_MARKERS=('Detected unclean MongoDB shutdown' 'Starting repair' 'was not properly shut down' 'database system was interrupted')
gate_unclean_shutdown() {
    local evidence="$1" marker
    for marker in "${GATE_UNCLEAN_MARKERS[@]}"; do
        if grep -qF -- "$marker" <<<"$evidence"; then
            printf '%s\n' "$marker"
            return 0
        fi
    done
    return 0
}
