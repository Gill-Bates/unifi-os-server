#!/usr/bin/env bash
#
# docker/healthcheck.sh
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

# Functional readiness probe for UniFi OS Server, shipped as /usr/local/bin/healthcheck.
# Prints one "CHECK <id> <OK|FAIL|UNKNOWN> <detail>" line per check, then "RESULT <state>".
# Exit codes: 0 all OK, 1 at least one FAIL, 2 no FAIL but something UNKNOWN, 64 usage error.
set -uo pipefail

CMD_TIMEOUT="${HEALTHCHECK_CMD_TIMEOUT:-10}"
INFORM_PORT=8080
HTTPS_PORT=443

usage() {
    cat <<'EOF'
Usage: healthcheck [-h|--help]

Checks that UniFi OS Server is functionally ready:
  systemd           systemd reports "running" (no failed unit)
  network-ready     the unit that owns the inform port reports controllerStatus READY via systemd notify
  inform-listener   TCP 8080 (device inform) is listening
  https-listener    TCP 443 (web UI) is listening

Exit codes: 0 healthy, 1 not healthy, 2 not determinable, 64 usage error.
EOF
}

case "${1:-}" in
    "") ;;
    -h|--help) usage; exit 0 ;;
    *) printf 'healthcheck: unknown argument: %s\n' "$1" >&2; usage >&2; exit 64 ;;
esac

N_FAIL=0
N_UNKNOWN=0

report() {  # report <id> <OK|FAIL|UNKNOWN> <detail>
    case "$2" in
        FAIL) N_FAIL=$((N_FAIL + 1)) ;;
        UNKNOWN) N_UNKNOWN=$((N_UNKNOWN + 1)) ;;
    esac
    printf 'CHECK %s %s %s\n' "$1" "$2" "$3"
}

# One line, no control characters, bounded length.
sanitize() { tr -c '[:print:]' ' ' | tr -s ' ' | cut -c1-200; }

check_systemd() {
    local state rc failed
    state="$(timeout "$CMD_TIMEOUT" systemctl is-system-running 2>/dev/null)"
    rc=$?
    state="$(printf '%s' "$state" | head -1 | sanitize)"
    if (( rc == 124 )); then
        report systemd UNKNOWN "systemctl did not answer within ${CMD_TIMEOUT}s"
        return
    fi
    case "$state" in
        running) report systemd OK "system state running" ;;
        starting|initializing) report systemd FAIL "still starting (state: $state)" ;;
        degraded)
            failed="$(timeout "$CMD_TIMEOUT" systemctl --failed --no-legend --plain 2>/dev/null \
                | awk '{print $1}' | paste -sd, - | sanitize)"
            report systemd FAIL "degraded, failed units: ${failed:-not listed}"
            ;;
        maintenance|stopping|offline) report systemd FAIL "system state $state" ;;
        *) report systemd UNKNOWN "system state not readable (${state:-no output})" ;;
    esac
}

# Evidence (CI run 48290713028, unifi.service status): the Network application is the Type=notify
# java unit whose sd_notify StatusText is JSON with "version", "info" and "controllerStatus":"READY",
# also while unconfigured. A unit is never recognised by its name. Origin: that unit's MainPID must
# own the inform listener (ss pid=, else the sole non-root socket UID equal to the MainPID's UID).
# Anything not proven is UNKNOWN; the optional /status endpoint on 8443 has no evidence and is unused.
check_network_ready() {
    local units shown candidates listing owners id pid status ctl uids puid sel how count=0
    if ! units="$(timeout "$CMD_TIMEOUT" systemctl list-units --type=service --state=running \
        --no-legend --plain 2>/dev/null)"; then
        report network-ready UNKNOWN "cannot list running units"
        return
    fi
    units="$(awk 'NF {print $1}' <<<"$units")"
    if [[ -z "$units" ]]; then
        report network-ready UNKNOWN "no running service units listed"
        return
    fi
    local -a unit_list
    mapfile -t unit_list <<<"$units"
    if ! shown="$(timeout "$CMD_TIMEOUT" systemctl show -p Id,Type,ActiveState,SubState,MainPID,StatusText \
        -- "${unit_list[@]}" 2>/dev/null)"; then
        report network-ready UNKNOWN "cannot read unit properties"
        return
    fi
    candidates="$(awk -v RS= -F'\n' '
        {
            type = ""; active = ""; sub_state = ""; status = ""; id = ""; pid = ""
            for (i = 1; i <= NF; i++) {
                if ($i ~ /^Id=/) id = substr($i, 4)
                else if ($i ~ /^Type=/) type = substr($i, 6)
                else if ($i ~ /^ActiveState=/) active = substr($i, 13)
                else if ($i ~ /^SubState=/) sub_state = substr($i, 10)
                else if ($i ~ /^MainPID=/) pid = substr($i, 9)
                else if ($i ~ /^StatusText=/) status = substr($i, 12)
            }
            if (type == "notify" && active == "active" && sub_state == "running" \
                && status ~ /^\{.*"version" *: *"[^"]+"/ && status ~ /"info" *: *\{/) {
                printf "%s\t%s\t%s\n", id, pid, status
            }
        }' <<<"$shown")"
    if [[ -z "$candidates" ]]; then
        report network-ready UNKNOWN "no running notify unit publishes a JSON status with version and info"
        return
    fi
    if ! listing="$(timeout "$CMD_TIMEOUT" ss -tlnpeH 2>/dev/null)"; then
        report network-ready UNKNOWN "ss failed, cannot tie the status to the inform listener"
        return
    fi
    owners="$(awk -v p="$INFORM_PORT" '$4 ~ ":" p "$"' <<<"$listing" | grep -oE 'pid=[0-9]+' | cut -d= -f2 | sort -u)"
    if [[ -n "$owners" ]]; then
        how="pid"
        while IFS=$'\t' read -r id pid status; do
            [[ "$pid" =~ ^[1-9][0-9]*$ ]] && grep -qxF "$pid" <<<"$owners" || continue
            sel="$id"$'\t'"$pid"$'\t'"$status"
            break
        done <<<"$candidates"
    else
        # Without CAP_SYS_PTRACE ss hides the owner pid, but the socket uid and /proc/<pid>/status stay readable.
        how="uid"
        uids="$(awk -v p="$INFORM_PORT" '$4 ~ ":" p "$" {
            u = "-"; for (i = 5; i <= NF; i++) if ($i ~ /^uid:[0-9]+$/) u = substr($i, 5)
            print u }' <<<"$listing" | sort -u)"
        if ! [[ "$uids" =~ ^[1-9][0-9]*$ ]]; then
            report network-ready UNKNOWN "no unambiguous non-root owner of TCP $INFORM_PORT is known, status origin not proven"
            return
        fi
        while IFS=$'\t' read -r id pid status; do
            [[ "$pid" =~ ^[1-9][0-9]*$ ]] || continue
            puid="$(awk '/^Uid:/ {print $2; exit}' "${HEALTHCHECK_PROC_ROOT:-/proc}/$pid/status" 2>/dev/null)"
            [[ "$puid" == "$uids" ]] || continue
            count=$((count + 1))
            sel="$id"$'\t'"$pid"$'\t'"$status"
        done <<<"$candidates"
        if ((count > 1)); then
            report network-ready UNKNOWN "$count notify units run as the uid $uids that owns TCP $INFORM_PORT, status origin ambiguous"
            return
        fi
    fi
    if [[ -z "${sel:-}" ]]; then
        report network-ready UNKNOWN "no notify unit with a status owns TCP $INFORM_PORT, status origin not proven"
        return
    fi
    IFS=$'\t' read -r id pid status <<<"$sel"
    ctl="$(sed -nE 's/.*"controllerStatus" *: *"([^"]*)".*/\1/p' <<<"$status" | head -1 | tr -cd 'A-Za-z0-9_-')"
    case "$ctl" in
        READY) report network-ready OK "$id (pid $pid, owns TCP $INFORM_PORT by $how) reports controllerStatus READY" ;;
        "") report network-ready UNKNOWN "$id owns TCP $INFORM_PORT but its status has no controllerStatus" ;;
        *) report network-ready FAIL "$id owns TCP $INFORM_PORT, controllerStatus $ctl" ;;
    esac
}

check_listener() {  # check_listener <id> <port>
    local listing
    if ! listing="$(timeout "$CMD_TIMEOUT" ss -tlnH 2>/dev/null)"; then
        report "$1" UNKNOWN "ss failed, listeners unknown"
        return
    fi
    # Column 4 of 'ss -tlnH' is the local address.
    if awk -v p="$2" '$4 ~ ":" p "$" {found = 1} END {exit !found}' <<<"$listing"; then
        report "$1" OK "TCP $2 listening"
    else
        report "$1" FAIL "TCP $2 not listening"
    fi
}

check_systemd
check_network_ready
check_listener inform-listener "$INFORM_PORT"
check_listener https-listener "$HTTPS_PORT"

if (( N_FAIL > 0 )); then
    printf 'RESULT FAIL\n'; exit 1
elif (( N_UNKNOWN > 0 )); then
    printf 'RESULT UNKNOWN\n'; exit 2
fi
printf 'RESULT PASS\n'
