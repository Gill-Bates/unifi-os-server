#!/usr/bin/env bash
#
# docker/uos-entrypoint.sh
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

# Entrypoint for UniFi OS Server runtime container.
# Based on lemker/unifi-os-server approach - runs systemd directly.
# -E: ERR trap is inherited by functions and subshells (see trap below)
# -e: exit on error
# -u: treat unset variables as errors (all optional vars use ${VAR:-} defaults)
# -o pipefail: pipe fails if any command in the pipe fails
set -Eeuo pipefail

# ERR trap: print file, line, and failing command to stderr before exiting.
# -E (errtrace) ensures this fires inside functions and subshells too.
# ${BASH_SOURCE[0]:-} guards the trap itself: when the script is fed to bash via
# stdin or -c, BASH_SOURCE is empty and set -u would abort *inside* the handler,
# swallowing the very error it was meant to report.
trap 'printf "[entrypoint] ERROR at %s:%s — command: %s\n" "${BASH_SOURCE[0]:-unknown}" "$LINENO" "$BASH_COMMAND" >&2' ERR

# Colors & Formatting
if [ -t 1 ] || [ "${FORCE_COLOR:-}" = "1" ]; then
    C_RESET="\033[0m"
    C_BOLD="\033[1m"
    C_DIM="\033[2m"
    C_BLUE="\033[38;5;33m"
    C_CYAN="\033[38;5;45m"
    C_GREEN="\033[38;5;35m"
    C_YELLOW="\033[38;5;214m"
    C_RED="\033[38;5;196m"
    C_WHITE="\033[97m"
    C_GRAY="\033[38;5;244m"
else
    C_RESET="" C_BOLD="" C_DIM="" C_BLUE="" C_CYAN=""
    C_GREEN="" C_YELLOW="" C_RED="" C_WHITE="" C_GRAY=""
fi

# Banner
printf '%b' "${C_BLUE}${C_BOLD}"
cat << 'BANNER'
             _    ___ _                                                     
            (_)  / __|_)                                                    
 _   _ ____  _ _| |__ _     ___   ___     ___ _____  ____ _   _ _____  ____ 
| | | |  _ \| (_   __) |   / _ \ /___)   /___) ___ |/ ___) | | | ___ |/ ___)
| |_| | | | | | | |  | |  | |_| |___ |  |___ | ____| |    \ V /| ____| |    
|____/|_| |_|_| |_|  |_|   \___/(___/   (___/|_____)_|     \_/ |_____)_|    
BANNER
printf "${C_RESET}"
printf "${C_GRAY}────────────────────────────────────────────────────────────────────────────${C_RESET}\n"
# Short SHA baked in at build time; local builds without git info show "unknown".
BUILD_COMMIT_SHORT="$(printf %.7s "${UOS_BUILD_COMMIT:-}")"
printf "  ${C_DIM}UniFi OS Server${C_RESET}  ${C_CYAN}https://github.com/Gill-Bates/unifi-os-server${C_RESET}  ${C_GRAY}(#%s)${C_RESET}\n" "${BUILD_COMMIT_SHORT:-unknown}"
printf "${C_GRAY}────────────────────────────────────────────────────────────────────────────${C_RESET}\n"
printf '%b\n\n' "${C_YELLOW}⚠️  Before raising an issue on Github, please check the diagnostics first. ⚠️${C_RESET}"

# Logging helpers (no timestamps; the container runtime adds them to logs)
log_section() {
    echo ""
    printf "  ${C_BLUE}${C_BOLD}▶ %s${C_RESET}\n" "$*"
    printf "  ${C_GRAY}──────────────────────────────────────────────${C_RESET}\n"
}
log_info()    { printf "  ${C_WHITE}  %s${C_RESET}\n" "$*"; }
log_success() { printf "  ${C_GREEN}  ✔ %s${C_RESET}\n" "$*"; }
log_warn()    { printf "  ${C_YELLOW}  ⚠ %s${C_RESET}\n" "$*" >&2; }
log_error()   { printf "  ${C_RED}  ✖ %s${C_RESET}\n" "$*" >&2; }

# chown may fail harmlessly (user not created yet, mount already owned); a chmod failure
# means a restrictive mount that breaks the service, so set -e surfaces it.
ensure_dir() {
    local dir="$1" owner="${2:-root}" perms="${3:-755}"
    mkdir -p "$dir"
    chown "$owner:$owner" "$dir" 2>/dev/null || true
    chmod "$perms" "$dir"
}

is_valid_uos_uuid() {
    printf '%s' "$1" | grep -Eqx '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-5[0-9a-fA-F]{3}-[89abAB][0-9a-fA-F]{3}-[0-9a-fA-F]{12}'
}

validate_uos_uuid() {
    local uuid="$1"

    if [ -z "$uuid" ] || printf '%s' "$uuid" | grep -Eq '[[:cntrl:]]'; then
        log_error "Invalid UOS_UUID"
        exit 1
    fi

    if ! is_valid_uos_uuid "$uuid"; then
        log_error "Invalid UOS_UUID: $uuid"
        exit 1
    fi
}

write_uos_uuid() {
    local uuid="$1"
    validate_uos_uuid "$uuid"
    printf '%s\n' "$uuid" > /data/uos_uuid
}

# Same rule as _valid_host in uos_diagnostics/checks/configuration.py: IPv4, IPv6 or a DNS host name.
is_valid_system_ip() {
    local value="$1" octet label group head rest
    local -a parts
    if [[ "$value" == *:* ]]; then
        [[ "$value" =~ ^[0-9A-Fa-f:]+$ && "$value" != *:::* && "$value" != *[!:]: ]] || return 1
        if [[ "$value" == *::* ]]; then
            head="${value%%::*}"
            rest="${value#*::}"
            [[ "$rest" != *::* ]] || return 1
            IFS=: read -ra parts <<<"${head}:${rest}"
            ((${#parts[@]} <= 7)) || return 1
        else
            IFS=: read -ra parts <<<"$value"
            ((${#parts[@]} == 8)) || return 1
        fi
        for group in "${parts[@]}"; do
            [[ -z "$group" || "$group" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
        done
        return 0
    fi
    if [[ "$value" =~ ^[0-9]+(\.[0-9]+){3}$ ]]; then
        IFS=. read -ra parts <<<"$value"
        for octet in "${parts[@]}"; do
            [[ "$octet" =~ ^(0|[1-9][0-9]{0,2})$ ]] && ((octet <= 255)) || return 1
        done
        return 0
    fi
    ((${#value} <= 253)) || return 1
    [[ "$value" != *. && "$value" != .* && "$value" != *..* ]] || return 1
    IFS=. read -ra parts <<<"$value"
    for label in "${parts[@]}"; do
        [[ "$label" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]] || return 1
    done
    [[ ! "${parts[${#parts[@]} - 1]}" =~ ^[0-9]+$ ]]
}
validate_system_ip() {
    local system_ip="$1"

    if [ -z "$system_ip" ] || printf '%s' "$system_ip" | grep -Eq '[[:cntrl:]]'; then
        log_error "Invalid UOS_SYSTEM_IP"
        exit 1
    fi

    if ! is_valid_system_ip "$system_ip"; then
        log_error "Invalid UOS_SYSTEM_IP: $system_ip"
        exit 1
    fi
}

validate_bool_env() {
    local name="$1" value="$2"

    case "$value" in
        true|false)
            ;;
        *)
            log_error "$name must be true or false"
            exit 1
            ;;
    esac
}

file_has_exact_content() {
    local path="$1" expected="$2"

    [ -f "$path" ] && [ ! -L "$path" ] && cmp -s "$path" <(printf '%s' "$expected")
}

remove_generated_file_if_exact() {
    local path="$1" expected="$2"

    if file_has_exact_content "$path" "$expected"; then
        rm -- "$path"
    fi
}

# Publish via rename so an interrupted start never leaves a partial drop-in behind.
write_file_atomically() {
    local path="$1" content="$2" tmp

    tmp="$(mktemp "$path.XXXXXX")" || return 1
    if ! { printf '%s' "$content" > "$tmp" && chmod 0644 "$tmp" && mv -f -- "$tmp" "$path"; }; then
        rm -f -- "$tmp"
        return 1
    fi
}

configure_rabbitmq_legacy_startup() {
    local platform="$1" dropin_dir="${2:-/etc/systemd/system/rabbitmq-server.service.d}"
    local legacy_override="$dropin_dir/override.conf"
    local compatibility_dropin="$dropin_dir/00-uos-rabbitmq-legacy.conf"
    local legacy_override_content=$'[Service]\nType=simple\n'
    local compatibility_dropin_content=$'[Service]\nType=simple\nExecStartPost=/usr/bin/timeout --kill-after=5s 120s /usr/sbin/rabbitmqctl wait --pid $MAINPID --timeout 115\n'

    case "$platform" in
        ""|synology|synology-legacy) ;;
        *)
            log_warn "Unknown HARDWARE_PLATFORM '$platform' (valid: synology, synology-legacy); using vendor RabbitMQ startup"
            ;;
    esac

    # Only the Synology paths ever generated the old override.conf; elsewhere it is user-owned.
    if is_synology_platform "$platform"; then
        remove_generated_file_if_exact "$legacy_override" "$legacy_override_content"
    fi

    if [ "$platform" != "synology-legacy" ]; then
        if is_synology_platform "$platform"; then
            remove_generated_file_if_exact "$compatibility_dropin" "$compatibility_dropin_content"
        fi
        return 0
    fi

    if [ -e "$compatibility_dropin" ] || [ -L "$compatibility_dropin" ]; then
        if file_has_exact_content "$compatibility_dropin" "$compatibility_dropin_content"; then
            return 0
        fi
        log_error "Refusing to overwrite existing RabbitMQ drop-in: $compatibility_dropin"
        return 1
    fi

    mkdir -p "$dropin_dir"
    # This sorts before vendor drop-ins so readiness finishes before their ExecStartPost hooks.
    write_file_atomically "$compatibility_dropin" "$compatibility_dropin_content"
}

is_synology_platform() {
    [ "$1" = "synology" ] || [ "$1" = "synology-legacy" ]
}

update_system_ip_property() {
    local properties_file="$1" system_ip="$2" temp_dir="$3" temp_file
    temp_file="$(mktemp "$temp_dir/system-properties.XXXXXX")" || return 1
    if ! sed "s|^system_ip=.*|system_ip=${system_ip}|" "$properties_file" > "$temp_file"; then
        rm -f -- "$temp_file"
        return 1
    fi
    # Truncate the original so a single-file bind mount keeps its inode, owner and mode.
    if ! cat "$temp_file" > "$properties_file"; then
        rm -f -- "$temp_file"
        return 1
    fi
    rm -f -- "$temp_file"
}

# Validate required environment variables (fail-fast)
if [ -z "${UOS_SERVER_VERSION:-}" ]; then
    log_error "UOS_SERVER_VERSION is not set"
    exit 1
fi
UOS_SHOW_JOURNAL="${UOS_SHOW_JOURNAL:-false}"
validate_bool_env "UOS_SHOW_JOURNAL" "$UOS_SHOW_JOURNAL"
# Fail closed before anything is written: refuse to start on unmigrated legacy data.
# shellcheck source=docker/uos-legacy-guard.sh
. /usr/local/lib/uos/legacy-guard.sh || { log_error "legacy guard missing"; exit 69; }
uos_legacy_guard "" || exit "$?"

log_section "Configuration"

# UniFi OS checks only the UUID format (version nibble '5' at index 14), so a random
# UUID with that nibble set is accepted.
if [ ! -f /data/uos_uuid ]; then
    if [ -n "${UOS_UUID:-}" ]; then
        write_uos_uuid "$UOS_UUID"
        log_success "UOS_UUID: $UOS_UUID"
    else
        UUID=$(cat /proc/sys/kernel/random/uuid)
        UOS_UUID="${UUID:0:14}5${UUID:15}"
        write_uos_uuid "$UOS_UUID"
        log_success "UOS_UUID: $UOS_UUID (generated)"
    fi
else
    EXISTING_UUID="$(tr -d '[:space:]' < /data/uos_uuid)"
    # Warn instead of abort: the persisted identity predates stricter validation and
    # replacing or refusing it would orphan an existing installation.
    if is_valid_uos_uuid "$EXISTING_UUID"; then
        log_success "UOS_UUID: $EXISTING_UUID (existing)"
    else
        log_warn "UOS_UUID in /data/uos_uuid has an unexpected format; keeping it unchanged"
    fi
fi

# Read version from env and write version string.
# Validate format before writing — UOS_SERVER_VERSION is read by UniFi
# components that parse /usr/lib/version; a control char or injection attempt
# should be caught here, consistent with the validation discipline elsewhere.
if ! printf '%s' "$UOS_SERVER_VERSION" | grep -Eq '^[0-9]+(\.[0-9]+){2,3}$'; then
    log_error "Invalid UOS_SERVER_VERSION: $UOS_SERVER_VERSION"
    exit 1
fi
# Console identity. On a real host these files are provisioned by the Ubiquiti
# installer; the extracted container image does not carry them, so we write them
# here. /sbin/ubnt-tools reads them and unifi-core refuses to start without a
# recognised model ("Unsupported console model: \"\"" in a crash loop).
#
# ubnt-tools reads the model from /usr/lib/app_model; the /usr/lib/version prefix
# carries the same constant so the two cannot drift apart.
UOS_APP_MODEL="UOSSERVER"
UOS_PRODUCT_NAME="UniFi OS Server"

echo "${UOS_APP_MODEL}.0000000.$UOS_SERVER_VERSION.0000000.000000.0000" > /usr/lib/version
printf '%s\n' "$UOS_APP_MODEL"    > /usr/lib/app_model
printf '%s\n' "$UOS_PRODUCT_NAME" > /usr/lib/product_name
log_success "Version: $UOS_SERVER_VERSION"
log_success "Console model: $UOS_APP_MODEL"

# Detect architecture and set firmware platform
ARCH="$(dpkg --print-architecture)"
if [ "$ARCH" = "amd64" ]; then
    FIRMWARE_PLATFORM=linux-x64
elif [ "$ARCH" = "arm64" ]; then
    FIRMWARE_PLATFORM=arm64
else
    log_error "FIRMWARE_PLATFORM not found for $ARCH"
    exit 1
fi

echo "$FIRMWARE_PLATFORM" > /usr/lib/platform
log_success "Platform: $FIRMWARE_PLATFORM"

# Create eth0 alias to tap0 (requires NET_ADMIN cap & macvlan kernel module loaded on host)
# This is OPTIONAL - some setups don't have tap0 or macvlan support.
if [ ! -d "/sys/devices/virtual/net/eth0" ] && [ -d "/sys/devices/virtual/net/tap0" ]; then
    if ip link add name eth0 link tap0 type macvlan 2>/dev/null; then
        if ! ip link set eth0 up 2>/dev/null; then
            log_warn "eth0 macvlan alias up failed — removing half-configured interface"
            ip link del eth0 2>/dev/null || true
        fi
    else
        log_warn "macvlan setup failed (tap0 exists but macvlan unavailable), continuing without eth0 alias"
    fi
fi

# Initialize service directories
ensure_dir "/var/log/nginx" "nginx" "755"
ensure_dir "/var/log/mongodb" "mongodb" "755"
ensure_dir "/var/log/rabbitmq" "rabbitmq" "755"

# Initialize unifi-core config dirs (required for unifi-core service to start)
if [ ! -d "/data/unifi-core/config/http" ]; then
    mkdir -p "/data/unifi-core/config/http"
    chown -R root:root /data/unifi-core/config
    chmod 755 /data/unifi-core/config
    chmod 755 /data/unifi-core/config/http
fi

# Several UniFi services can take multiple minutes to bootstrap on first boot.
# Raise their systemd start timeout so systemd does not kill them prematurely.
set_start_timeout_override() {
    local service_name="$1"
    mkdir -p "/etc/systemd/system/${service_name}.service.d"
    {
        echo "[Service]"
        echo "TimeoutStartSec=10min"
    } > "/etc/systemd/system/${service_name}.service.d/timeout.conf"
}

for service_name in unifi-core ulp-go unifi-credential-server uid-agent ucs-agent unifi-directory unifi; do
    set_start_timeout_override "$service_name"
done

# PostgreSQL is not touched here: the entrypoint creates, drops, renames or modifies no cluster,
# database, role or data directory, and the image seeds its own databases (UniFi OS 6.x).

# Cluster names of one major found as data directory or in UniFi/Debian cluster configuration.
# UniFi OS 6 runs more than one cluster (postgresql@14-apps and -main), so "main" is not implied.
list_pg_clusters() {
    local root="$1" major="$2" path name start
    {
        for path in "$root/var/lib/postgresql/$major"/*/PG_VERSION; do
            [ -f "$path" ] || continue
            path="${path%/PG_VERSION}"
            printf '%s\n' "${path##*/}"
        done
        for path in "$root/etc/default/postgresql/$major-"*; do
            [ -f "$path" ] || continue
            name="${path##*/}"
            printf '%s\n' "${name#"$major"-}"
        done
        # Enabled postgresql@<major>-<cluster> units, also dangling links: the image names its instances there.
        for path in "$root"/etc/systemd/system/*.wants/postgresql@"$major"-*.service; do
            [ -e "$path" ] || [ -L "$path" ] || continue
            name="${path##*/postgresql@"$major"-}"
            printf '%s\n' "${name%.service}"
        done
        for path in "$root/etc/postgresql/$major"/*/postgresql.conf; do
            [ -f "$path" ] || continue
            path="${path%/postgresql.conf}"
            start="auto"
            if [ -f "$path/start.conf" ]; then
                start="$(sed -n '/^[[:space:]]*#/d; /^[[:space:]]*$/d; s/^[[:space:]]*\([a-z]*\).*/\1/p; q' "$path/start.conf")"
            fi
            if [ "$start" = "auto" ]; then
                printf '%s\n' "${path##*/}"
            fi
        done
    } | grep -E '^[a-zA-Z0-9_-]+$' | sort -u || true
}


# Apply Synology patches
SYS_VENDOR="/sys/class/dmi/id/sys_vendor"
if { [ -f "$SYS_VENDOR" ] && grep -qs "Synology" "$SYS_VENDOR"; } \
    || is_synology_platform "${HARDWARE_PLATFORM:-}"; then
    if is_synology_platform "${HARDWARE_PLATFORM:-}"; then
        log_info "HARDWARE_PLATFORM=${HARDWARE_PLATFORM}, applying patches..."
    else
        log_info "Synology hardware detected via DMI, applying patches..."
    fi

    # Set postgresql overrides for every detected cluster of every installed major.
    # <major>-main is added only while no cluster of any major checked so far was found.
    PG_UNITS=()
    for pg_bin_path in /usr/lib/postgresql/*/bin/postgres; do
        [ -x "$pg_bin_path" ] || continue
        pg_major="${pg_bin_path#/usr/lib/postgresql/}"
        pg_major="${pg_major%%/*}"
        while IFS= read -r pg_unit_cluster; do
            [ -n "$pg_unit_cluster" ] && PG_UNITS+=("${pg_major}-${pg_unit_cluster}")
        done < <(list_pg_clusters "" "$pg_major")
        if [ "${#PG_UNITS[@]}" -eq 0 ]; then
            PG_UNITS+=("${pg_major}-main")
        fi
    done
    for pg_unit in ${PG_UNITS[@]+"${PG_UNITS[@]}"}; do
        mkdir -p "/etc/systemd/system/postgresql@${pg_unit}.service.d"
        {
            echo "[Service]"
            echo "PIDFile="
        } > "/etc/systemd/system/postgresql@${pg_unit}.service.d/override.conf"
    done
    # Set ulp-go overrides
    mkdir -p /etc/systemd/system/ulp-go.service.d
    {
        echo "[Service]"
        echo "Type=simple"
    } > /etc/systemd/system/ulp-go.service.d/override.conf

    log_success "Synology patches applied"
fi

# Keep the vendor Type=notify default unless the explicit legacy platform value is selected.
configure_rabbitmq_legacy_startup "${HARDWARE_PLATFORM:-}"

# Set UOS_SYSTEM_IP for device adoption
UNIFI_SYSTEM_PROPERTIES="/data/unifi/data/system.properties"
if [ -n "${UOS_SYSTEM_IP:-}" ]; then
    validate_system_ip "$UOS_SYSTEM_IP"
    mkdir -p "$(dirname "$UNIFI_SYSTEM_PROPERTIES")"
    if [ ! -f "$UNIFI_SYSTEM_PROPERTIES" ]; then
        install -o unifi -g unifi -m 0644 /dev/null "$UNIFI_SYSTEM_PROPERTIES"
        printf 'system_ip=%s\n' "$UOS_SYSTEM_IP" > "$UNIFI_SYSTEM_PROPERTIES"
    else
        if grep -q "^system_ip=.*" "$UNIFI_SYSTEM_PROPERTIES"; then
            if ! update_system_ip_property "$UNIFI_SYSTEM_PROPERTIES" "$UOS_SYSTEM_IP" /run; then
                log_error "Could not update system_ip in $UNIFI_SYSTEM_PROPERTIES"
                exit 1
            fi
        else
            printf 'system_ip=%s\n' "$UOS_SYSTEM_IP" >> "$UNIFI_SYSTEM_PROPERTIES"
        fi
    fi
    log_success "System IP: $UOS_SYSTEM_IP"
fi

log_section "Starting Services"
log_info "Handing off to systemd..."
log_info "The first start can take several minutes. Set UOS_SHOW_JOURNAL=true to follow progress."
printf "\n  ${C_GRAY}──────────────────────────────────────────────${C_RESET}\n\n"

# Keep journal in RAM only — no on-disk journal needed in a container.
mkdir -p /etc/systemd/journald.conf.d
{
    echo "[Journal]"
    echo "Storage=volatile"
} > /etc/systemd/journald.conf.d/docker.conf

# Forward journal output to Docker logs only when explicitly requested.
# This debug helper is best-effort; if journald restarts, the follower may need
# the container to be restarted before Docker logs follow the journal again.
#
# Why not TTYPath=/dev/stdout in journald.conf?
# When systemd starts journald as a service, it sets up journald's stdio
# independently (not inheriting PID 1's fds).  Opening /dev/stdout from
# inside journald reaches journald's own fd 1, not Docker's log pipe —
# so nothing appears in `docker logs`.
#
# Instead, start a journalctl follower HERE, before exec'ing into systemd.
# The subshell retains its own copy of fd 1 (= Docker's log pipe, inherited
# from this entrypoint process) and continues running as an orphan re-parented
# to systemd after exec.  systemd does not kill orphaned processes during
# normal operation; they are only cleaned up on container shutdown.
# A /run lock makes this idempotent if the entrypoint is ever re-entered in the
# same container lifecycle.
JOURNAL_FORWARDER_LOCK="/run/uos-journal-forwarder.lock"
if [ "$UOS_SHOW_JOURNAL" = "true" ] && [ ! -e "$JOURNAL_FORWARDER_LOCK" ]; then
    : > "$JOURNAL_FORWARDER_LOCK"
    (
        # Wait for journald's socket — it becomes available a few seconds
        # after systemd starts journald.service.
        i=0
        while [ $i -lt 60 ] && [ ! -S /run/systemd/journal/socket ]; do
            sleep 1
            i=$((i + 1))
        done
        if [ ! -S /run/systemd/journal/socket ]; then
            printf '[journal-forwarder] journald socket not available after 60 s\n' >&2
            exit 0
        fi
        # The socket may exist slightly before journald's journal directory is
        # fully initialised (/run/log/journal). Retry journalctl up to 10 times
        # with a 1 s backoff so a short startup race does not silence the forwarder.
        attempts=0
        while [ $attempts -lt 10 ]; do
            journalctl -f --output=short-iso-precise --no-hostname 2>/dev/null && break
            attempts=$((attempts + 1))
            sleep 1
        done
    ) &
fi

# Hand off to systemd (becomes PID 1).
exec /sbin/init
