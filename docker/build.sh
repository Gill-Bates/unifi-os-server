#!/usr/bin/env bash
#
# docker/build.sh
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

# Build UniFi OS Server images by extracting the inner uosserver image from the Ubiquiti installer.
#
# This follows the lemker/unifi-os-server approach:
# 1. Run the installer (it fails at container start, but extracts the uosserver image)
# 2. Copy the extracted image from podman storage
# 3. Build a runtime image that runs systemd directly (no nested podman)
#
# Architecture:
#   Docker Host
#   └── Extractor Container (outer)
#       └── Podman
#           └── uosserver Container (inner)
#
# The installer runs in the outer container, imports the uosserver image into podman,
# then tries to start the inner container. The inner container fails (no systemd in build),
# but the image is extracted to /output/uosserver.tar.

# P1: Source-guard must be the very first executed logic — before set -euo pipefail
# and before any variable assignments — so that sourcing the script neither
# activates strict-mode in the caller's shell nor leaks variables into it.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then
    printf '[build] This script must be executed, not sourced. Use ./build.sh or bash ./build.sh.\n' >&2
    return 1 2>/dev/null || exit 1
fi

# Require Bash >= 4.4: empty-array expansion under set -u (${arr[@]}) is safe
# only from 4.4 onward. macOS ships Bash 3.2 — catch it here instead of dying
# cryptically mid-build.
if (( BASH_VERSINFO[0] < 4 || ( BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4 ) )); then
    printf '[build] Bash >= 4.4 required (found %s). On macOS: brew install bash\n' "$BASH_VERSION" >&2
    exit 1
fi

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "${SCRIPT_DIR}/.." && pwd)"

REGISTRY_LIB="${SCRIPT_DIR}/lib/registry-version.sh"
if [[ ! -r "$REGISTRY_LIB" ]]; then
    printf '[build] Missing required library: %s\n' "$REGISTRY_LIB" >&2
    exit 1
fi
# shellcheck source=lib/registry-version.sh
source "$REGISTRY_LIB"

GATE_LIB="${SCRIPT_DIR}/lib/release-gate.sh"
if [[ ! -r "$GATE_LIB" ]]; then
    printf '[build] Missing required library: %s\n' "$GATE_LIB" >&2
    exit 1
fi
# shellcheck source=lib/release-gate.sh
source "$GATE_LIB"
PYZ_LIB="${SCRIPT_DIR}/lib/diagnostics-pyz.sh"
if [[ ! -r "$PYZ_LIB" ]]; then
    printf '[build] Missing required library: %s\n' "$PYZ_LIB" >&2
    exit 1
fi
# shellcheck source=lib/diagnostics-pyz.sh
source "$PYZ_LIB"

load_dotenv_defaults() {
    local env_file="${REPO_ROOT}/docker/build.env"
    [[ -f "$env_file" ]] || return 0

    local line key value
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ -z "$line" || "$line" =~ ^[[:space:]]*# ]] && continue

        if ! [[ "$line" =~ ^[[:space:]]*([A-Z_][A-Z0-9_]*)[[:space:]]*=(.*)$ ]]; then
            printf '%s\n' "[build] Invalid build.env line: $line" >&2
            exit 1
        fi

        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"

        # Strip inline comments (value # comment → value).
        # Only strip when the comment marker is preceded by whitespace so that
        # URLs with fragment-like '#' characters are preserved.
        value="${value%%[[:space:]]#*}"

        # Trim leading and trailing whitespace from the value.
        value="${value#"${value%%[![:space:]]*}"}"
        value="${value%"${value##*[![:space:]]}"}"

        if [[ ${#value} -ge 2 ]]; then
            case "$value" in
                '"'*)
                    if [[ "${value: -1}" == '"' ]]; then
                        value="${value:1:${#value}-2}"
                    fi
                    ;;
                "'"*)
                    if [[ "${value: -1}" == "'" ]]; then
                        value="${value:1:${#value}-2}"
                    fi
                    ;;
            esac
        fi

        case "$key" in
            IMAGE_NAME|PLATFORMS|PUSH|PROMOTE_LATEST|DOWNLOAD_API_URL|UNIFI_OS_URL_X64|UNIFI_OS_URL_ARM64|VERSION|BUILD_ARTIFACTS_DIR|BUILD_DATE|PRESERVE_FAILURE_CONTAINERS|SKIP_VALIDATION|EXPORT_FAILURE_FILESYSTEM)
                [[ -n "${!key:-}" ]] || printf -v "$key" '%s' "$value"
                ;;
            *)
                printf '%s\n' "[build] Unsupported build.env key: $key" >&2
                exit 1
                ;;
        esac
    done < "$env_file"
}

load_dotenv_defaults

IMAGE_NAME="${IMAGE_NAME:-giiibates/unifi-os-server}"
PLATFORMS="${PLATFORMS:-linux/amd64,linux/arm64}"
PUSH="${PUSH:-false}"
VERSION="${VERSION:-}"
PROMOTE_LATEST="${PROMOTE_LATEST:-auto}"
# Left empty when unset: the directory is minted lazily by ensure_artifacts_dir()
# via mktemp so the name is unpredictable (CWE-377). A PID-based name in the
# world-writable /tmp can be pre-created by another local user as a symlink,
# and `mkdir -p` happily follows it — writing build artifacts, as root, into
# whatever it points at. Deferring creation also keeps `--help` from leaving
# stray directories behind.
BUILD_ARTIFACTS_DIR="${BUILD_ARTIFACTS_DIR:-}"
DOWNLOAD_API_URL="${DOWNLOAD_API_URL:-https://download.svc.ui.com/v1/downloads/products/slugs/unifi-os-server}"
PRESERVE_FAILURE_CONTAINERS="${PRESERVE_FAILURE_CONTAINERS:-true}"
PINNED_BUILD_INPUT=false
if [[ -n "$VERSION" || -n "${UNIFI_OS_URL_X64:-}" || -n "${UNIFI_OS_URL_ARM64:-}" ]]; then
    PINNED_BUILD_INPUT=true
fi

# Minimum tar size for a valid uosserver image (MB).
# Real images are >1500MB; this threshold catches truncated/empty extractions.
MIN_TAR_SIZE_MB=500

# BUILD_DATE should be set externally when the caller wants to control it.
# Otherwise derive it from the current git commit for reproducible rebuilds,
# falling back to wall-clock time only when git metadata is unavailable.
if [[ -z "${BUILD_DATE:-}" ]]; then
    BUILD_DATE=$(git -C "$REPO_ROOT" log -1 --format=%cI 2>/dev/null || date -u +%Y-%m-%dT%H:%M:%SZ)
fi

# The commit of the checked-out source being built; the workflow checks it out into source/.
if [[ -z "${VCS_REF:-}" ]]; then
    VCS_REF=$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || true)
fi
[[ "$VCS_REF" =~ ^[0-9a-f]{7,40}$ ]] || VCS_REF="unknown"

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# Disable colors when stderr is not a TTY or when NO_COLOR is set (per no-color.org).
if [[ ! -t 2 || -n "${NO_COLOR:-}" ]]; then
    RED='' GREEN='' YELLOW='' BLUE='' NC=''
fi

amd64_url=""
arm64_url=""
declare -a requested_platforms=()
declare -a arch_image_tags=()
declare -a arch_validation_results=()
declare -a arch_image_digests=()
declare -a cleanup_containers=()
DIAGNOSTICS_PYZ_DIR=""
DIAGNOSTICS_PYZ_SHA=""
# Host directories mounted into validation containers, and the image used to remove them
# (the container writes them as root, so the CI user cannot rm -rf them).
COMPOSE_BASE_DIR=""
COMPOSE_CLEANUP_IMAGE=""
HOST_ARCH=""

# LOGGING (all to stderr to not pollute stdout for return values)

log() {
    printf '%s %b[build]%b %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${GREEN}" "${NC}" "$*" >&2
}

warn() {
    printf '%s %b[warn]%b %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${YELLOW}" "${NC}" "$*" >&2
}

error() {
    printf '%s %b[error]%b %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${RED}" "${NC}" "$*" >&2
}

diag() {
    printf '%s %b[diag]%b %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "${BLUE}" "${NC}" "$*" >&2
}

fatal() {
    error "$@"
    exit 1
}

# ARTIFACT DIRECTORY

# Resolve BUILD_ARTIFACTS_DIR on first use and make sure it exists.
# An unset value is minted with mktemp -d (mode 0700, unpredictable name) so a
# local attacker cannot pre-create the path as a symlink and redirect our writes.
# CI sets BUILD_ARTIFACTS_DIR to ${RUNNER_TEMP}/uos-build-<arch>; its failure-artifact upload
# globs on that prefix (.github/workflows/03-docker-build.yml). An explicitly provided
# BUILD_ARTIFACTS_DIR is the caller's responsibility and is used as-is.
ensure_artifacts_dir() {
    if [[ -z "$BUILD_ARTIFACTS_DIR" ]]; then
        BUILD_ARTIFACTS_DIR="$(mktemp -d /tmp/uos-build-XXXXXXXX)" \
            || fatal "Could not create a temporary artifacts directory under /tmp"
    fi

    mkdir -p "$BUILD_ARTIFACTS_DIR" || fatal "Could not create artifacts directory: $BUILD_ARTIFACTS_DIR"
}

# CONTAINER STATE MODEL

get_container_state() {
    local container_name="$1"
    local state
    state=$(timeout 15 docker inspect --format '{{.State.Status}}' "$container_name" 2>/dev/null) || {
        printf 'missing\n'
        return
    }
    printf '%s\n' "$state"
}

get_container_exit_code() {
    local container_name="$1"
    timeout 15 docker inspect --format '{{.State.ExitCode}}' "$container_name" 2>/dev/null || printf '255\n'
}

get_container_oom_killed() {
    local container_name="$1"
    timeout 15 docker inspect --format '{{.State.OOMKilled}}' "$container_name" 2>/dev/null || printf 'false\n'
}

get_container_error() {
    local container_name="$1"
    timeout 15 docker inspect --format '{{.State.Error}}' "$container_name" 2>/dev/null || printf '\n'
}

get_container_started_at() {
    local container_name="$1"
    timeout 15 docker inspect --format '{{.State.StartedAt}}' "$container_name" 2>/dev/null || printf '\n'
}

get_container_finished_at() {
    local container_name="$1"
    timeout 15 docker inspect --format '{{.State.FinishedAt}}' "$container_name" 2>/dev/null || printf '\n'
}

container_exists() {
    local container_name="$1"
    # Bounded like every other docker call reachable from the cleanup trap:
    # a hung daemon must not be able to stall termination indefinitely.
    timeout 15 docker inspect "$container_name" >/dev/null 2>&1
}

# Format container state as plain text to stdout.
# Use this when the output must be captured or redirected to a file.
format_container_state() {
    local container_name="$1"
    local prefix="${2:-}"

    if ! container_exists "$container_name"; then
        printf '%sContainer '\''%s'\'': does not exist\n' "$prefix" "$container_name"
        return 0
    fi

    local state exit_code oom_killed error_msg started finished
    state=$(get_container_state "$container_name")
    exit_code=$(get_container_exit_code "$container_name")
    oom_killed=$(get_container_oom_killed "$container_name")
    error_msg=$(get_container_error "$container_name")
    started=$(get_container_started_at "$container_name")
    finished=$(get_container_finished_at "$container_name")

    printf '%sContainer '\''%s'\'':\n' "$prefix" "$container_name"
    printf '%s  state:      %s\n' "$prefix" "$state"
    printf '%s  exit_code:  %s\n' "$prefix" "$exit_code"
    printf '%s  oom_killed: %s\n' "$prefix" "$oom_killed"
    printf '%s  started:    %s\n' "$prefix" "$started"
    printf '%s  finished:   %s\n' "$prefix" "$finished"
    [[ -z "$error_msg" ]] || printf '%s  error:      %s\n' "$prefix" "$error_msg"
}

# Print full container state to stderr via diag() for live CI visibility.
# To capture state into a file use format_container_state instead.
print_container_state() {
    local container_name="$1"
    local prefix="${2:-}"
    # format_container_state writes to stdout; redirect into diag one line at a time
    # so that each line gets the standard [diag] timestamp prefix.
    while IFS= read -r line; do
        diag "$line"
    done < <(format_container_state "$container_name" "$prefix")
}

# FAILURE PRESERVATION

# Gate evidence from inside the running container: listener owners, unit properties, the uid of
# every notify unit's MainPID and the full healthcheck output. Every capture is bounded and tolerant.
capture_gate_evidence() {
    local container_name="$1" prefix="$2"
    timeout 20 docker exec "$container_name" ss -tlnpeH > "${prefix}-ss-tlnpeH.txt" 2>&1 || true
    timeout 20 docker exec "$container_name" ss -tlneH > "${prefix}-ss-tlneH.txt" 2>&1 || true
    timeout 30 docker exec "$container_name" bash -c '
        units=$(systemctl list-units --type=service --state=running --no-legend --plain | awk "NF {print \$1}")
        [ -n "$units" ] || exit 0
        systemctl show -p Id,Type,ActiveState,SubState,MainPID,StatusText -- $units
    ' > "${prefix}-systemctl-show.txt" 2>&1 || true
    awk -v RS= -F'\n' '
        { type = ""; id = ""; pid = ""
          for (i = 1; i <= NF; i++) {
              if ($i ~ /^Id=/) id = substr($i, 4)
              else if ($i ~ /^Type=/) type = substr($i, 6)
              else if ($i ~ /^MainPID=/) pid = substr($i, 9)
          }
          if (type == "notify" && pid ~ /^[1-9][0-9]*$/) print id, pid }' \
        "${prefix}-systemctl-show.txt" 2>/dev/null | {
        local unit pid
        while read -r unit pid; do
            printf '== %s MainPID %s\n' "$unit" "$pid"
            timeout 10 docker exec "$container_name" grep -E '^(Uid|Gid):' "/proc/${pid}/status" 2>&1 || true
        done
    } > "${prefix}-notify-uids.txt" 2>&1 || true
    local healthcheck_rc
    if timeout 40 docker exec "$container_name" healthcheck > "${prefix}-healthcheck.txt" 2>&1; then
        healthcheck_rc=0
    else
        healthcheck_rc=$?
    fi
    printf 'exit code: %s\n' "$healthcheck_rc" >> "${prefix}-healthcheck.txt" || true
}
# Read-only PostgreSQL layout of the image: which clusters exist, who owns them, their ports and
# which clients are connected. Settles which cluster the UniFi services use.
capture_pg_layout() {
    local container_name="$1" prefix="$2"
    timeout 40 docker exec "$container_name" bash -c '
        section() { printf "\n== %s\n" "$*"; }
        section pg_lsclusters; pg_lsclusters 2>&1
        section "cluster ports"; grep -HE "^[[:space:]]*port[[:space:]]*=" /etc/postgresql/*/*/postgresql.conf 2>&1
        section "cluster dirs"; stat -c "%n %U:%G %w %y" /etc/postgresql/*/* /var/lib/postgresql/*/* 2>&1
        section "package owner"; dpkg -S /etc/postgresql/14/main /etc/postgresql/14/apps 2>&1
        section "enabled units and defaults"; ls -l /etc/systemd/system/*.wants/postgresql@* /etc/default/postgresql* 2>&1
        section "established connections"; ss -tneH state established 2>&1
        section "unit files naming postgres"; grep -rIls -e postgres -e 5432 -e 5433 /etc/systemd/system /usr/lib/systemd/system /etc/unifi-core 2>&1 | head -50
        section "ports named in UniFi configs"; grep -rIsoE "(port|PORT)[^0-9a-zA-Z]{1,6}54[0-9]{2}" /etc/unifi-core /usr/share/unifi-core/app/config 2>&1 | head -50
    ' > "${prefix}-postgres-layout.txt" 2>&1 || true
}
# Always preserve failure artifacts - this is critical for debugging
preserve_failure() {
    local container_name="$1"
    local arch="$2"
    local phase="$3"
    local reason="$4"
    local extract_dir="${5:-}"

    ensure_artifacts_dir
    local timestamp
    timestamp=$(date -u +%Y%m%d-%H%M%S)
    local prefix="${BUILD_ARTIFACTS_DIR}/failure-${arch}-${phase}-${timestamp}"

    warn "=== FAILURE PRESERVATION ==="
    warn "Phase: $phase"
    warn "Reason: $reason"
    warn "Artifacts: ${prefix}*"

    # Save reason
    {
        echo "Phase: $phase"
        echo "Reason: $reason"
        echo "Timestamp: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
        echo "Container: $container_name"
        echo "Architecture: $arch"
        echo "Version: ${VERSION:-unknown}"
    } > "${prefix}-reason.txt"

    # Check if container still exists
    if ! container_exists "$container_name"; then
        warn "Container '$container_name' no longer exists - limited diagnostics available"
        echo "Container did not exist at time of failure preservation" >> "${prefix}-reason.txt"
        return
    fi

    # Save container state (stdout → file via format_container_state)
    format_container_state "$container_name" "  " >> "${prefix}-reason.txt"

    # Save full inspect
    diag "Saving docker inspect..."
    timeout 20 docker inspect "$container_name" > "${prefix}-inspect.json" 2>&1 || true

    # Bound diagnostic output even when a container has produced excessive logs.
    diag "Saving container logs..."
    timeout 30 docker logs --tail 10000 "$container_name" 2>&1 | head -c 2097152 > "${prefix}-stdout.log" || true

    # Systemd state from inside the container.
    # `docker logs` stops at "Handing off to systemd" unless UOS_SHOW_JOURNAL=true,
    # so without this a validation failure records *which* unit is inactive but
    # never *why*. Only meaningful while the container is still up, which is the
    # normal case for a validation failure (the container is deliberately kept).
    if [[ "$(get_container_state "$container_name")" == "running" ]]; then
        diag "Capturing systemd state..."
        timeout 20 docker exec "$container_name" \
            systemctl list-units --state=failed --no-pager --no-legend \
            > "${prefix}-systemd-failed.txt" 2>&1 || true
        timeout 20 docker exec "$container_name" \
            systemctl status --no-pager --full --lines=50 unifi-core unifi nginx mongodb unifi-mongodb \
            > "${prefix}-systemd-status.txt" 2>&1 || true
        capture_gate_evidence "$container_name" "$prefix"
        capture_pg_layout "$container_name" "$prefix"
        timeout 30 docker exec "$container_name" \
            journalctl --no-pager --lines=500 --priority=warning --output=short-iso \
            > "${prefix}-journal.txt" 2>&1 || true

        # Surface the failed units directly in the CI log — the artifact is only
        # reachable after the run, the log is what someone reads first.
        if [[ -s "${prefix}-systemd-failed.txt" ]]; then
            warn "--- failed systemd units ---"
            head -20 "${prefix}-systemd-failed.txt" >&2 || true
            warn "--- end failed units ---"
        fi
    fi

    # If both logs are empty, the container likely crashed before producing output.
    # Check the bind-mounted extract.log first — it's written before docker logging
    # initialises and therefore survives sub-100ms crashes.
    if [[ ! -s "${prefix}-stdout.log" && ! -s "${prefix}-stderr.log" ]]; then
        warn "Container logs are empty (container likely crashed before producing output)"

        # Try to recover the bind-mounted extract.log (survives any crash timing)
        local extract_log=""
        if [[ -n "$extract_dir" ]]; then
            extract_log="${extract_dir}/extract.log"
        fi
        if [[ -n "$extract_log" && -s "$extract_log" ]]; then
            tail -c 2097152 "$extract_log" > "${prefix}-extract.log" 2>/dev/null || true
            warn "--- extract.log (last 50 lines) ---"
            tail -50 "${prefix}-extract.log" >&2 || true
            warn "--- end extract.log ---"
        else
            # Also try copying directly from the stopped container filesystem
            timeout 30 docker cp "${container_name}:/output/extract.log" - 2>/dev/null \
                | tar -xO 2>/dev/null | head -c 2097152 > "${prefix}-extract.log" || true
            if [[ -s "${prefix}-extract.log" ]]; then
                warn "--- extract.log from container (last 50 lines) ---"
                tail -50 "${prefix}-extract.log" >&2 || true
                warn "--- end extract.log ---"
            fi
        fi

        {
            echo "=== Container logs were empty ==="
            echo "This usually means the process crashed at startup (exec format error,"
            echo "missing interpreter, immediate set -euo pipefail failure, or cgroup/namespace issue)."
            echo ""
            echo "Exit code: $(get_container_exit_code "$container_name")"
            echo "Started at: $(get_container_started_at "$container_name")"
            echo "Finished at: $(get_container_finished_at "$container_name")"
            echo ""
            echo "=== Container state (JSON) ==="
            timeout 20 docker inspect --format '{{json .State}}' "$container_name" 2>/dev/null | jq . 2>/dev/null || true
        } > "${prefix}-crash-diagnostic.txt"
    fi

    # Save filesystem only if explicitly requested (can be multi-GB and slow)
    local state
    state=$(get_container_state "$container_name")
    if [[ "${EXPORT_FAILURE_FILESYSTEM:-false}" == "true" ]]; then
        if [[ "$state" == "exited" || "$state" == "dead" || "$state" == "running" ]]; then
            diag "Exporting container filesystem (EXPORT_FAILURE_FILESYSTEM=true)..."
            docker export "$container_name" > "${prefix}-filesystem.tar" 2>/dev/null || true
        fi
    else
        diag "Skipping filesystem export (set EXPORT_FAILURE_FILESYSTEM=true to enable)"
    fi

    # Extract stub logs even from stopped containers; /tmp may be tmpfs-backed.
    timeout 30 docker cp "$container_name:/var/log/systemctl-stub.log" - 2>/dev/null \
        | tar -xO 2>/dev/null | head -c 2097152 > "${prefix}-systemctl-stub.log" || \
        timeout 30 docker cp "$container_name:/tmp/systemctl-stub.log" - 2>/dev/null \
        | tar -xO 2>/dev/null | head -c 2097152 > "${prefix}-systemctl-stub.log" || true

    # Try to get inner podman state if possible
    if [[ "$state" == "running" ]]; then
        diag "Capturing inner podman state..."
        timeout 30 docker exec "$container_name" podman ps -a > "${prefix}-podman-ps.txt" 2>&1 || true
        timeout 30 docker exec "$container_name" podman images > "${prefix}-podman-images.txt" 2>&1 || true
        timeout 30 docker exec "$container_name" podman logs --tail 10000 uosserver 2>&1 | head -c 2097152 > "${prefix}-podman-uosserver.log" || true
    fi

    warn "Failure artifacts saved to: ${prefix}*"
}

# CLEANUP

cleanup() {
    local exit_code="${1:-$?}"
    trap - EXIT ERR

    # On failure, preserve containers for debugging if PRESERVE_FAILURE_CONTAINERS=true
    if (( exit_code != 0 )) && [[ "$PRESERVE_FAILURE_CONTAINERS" == "true" ]]; then
        if (( ${#cleanup_containers[@]} > 0 )); then
            warn "Preserving ${#cleanup_containers[@]} container(s) for failure analysis"
            warn "Set PRESERVE_FAILURE_CONTAINERS=false to auto-remove on failure"
            for container_name in "${cleanup_containers[@]}"; do
                [[ -n "$container_name" ]] || continue
                if container_exists "$container_name"; then
                    # Extractor and validation containers are stopped, not removed: nothing privileged
                    # keeps running after the build; `docker start` reopens one for docker exec.
                    timeout 30 docker stop -t 10 "$container_name" >/dev/null 2>&1 \
                        || warn "  Could not stop container within 30s: $container_name"
                    diag "  Preserved (stopped): $container_name"
                fi
            done
            exit "$exit_code"
        fi
    fi

    if (( ${#cleanup_containers[@]} > 0 )); then
        log "Cleaning up ${#cleanup_containers[@]} container(s)..."
        for container_name in "${cleanup_containers[@]}"; do
            [[ -n "$container_name" ]] || continue
            # Bounded: this runs from the EXIT/ERR trap, so an unresponsive docker
            # daemon or a container stuck in uninterruptible I/O would otherwise
            # block the script from ever terminating and hold the CI runner open.
            # A leaked container is far cheaper than a wedged pipeline.
            if container_exists "$container_name"; then
                timeout 30 docker rm -f "$container_name" >/dev/null 2>&1 \
                    || warn "  Could not remove container within 30s: $container_name"
            fi
        done
    fi

    remove_compose_dirs

    exit "$exit_code"
}

trap 'cleanup $?' EXIT

# Helper to remove container from cleanup array
# (Prevents successful containers from being deleted on later failures)
remove_from_cleanup() {
    local name="$1"
    local new_array=()
    for c in "${cleanup_containers[@]}"; do
        [[ "$c" != "$name" ]] && new_array+=("$c")
    done
    cleanup_containers=("${new_array[@]}")
}

# UTILITIES

require_cmd() {
    command -v "$1" >/dev/null 2>&1 || fatal "Missing required command: $1"
}

extract_version_from_url() {
    local url="$1"
    local version
    version="$(sed -E 's|.*-([0-9]+(\.[0-9]+){2,3})-.*|\1|' <<<"$url")"
    [[ -n "$version" && "$version" != "$url" ]] || fatal "Could not derive version from URL: $url"
    printf '%s\n' "$version"
}

validate_version() {
    local version="$1"
    [[ "$version" =~ ^[0-9]+(\.[0-9]+){2,3}$ ]] || fatal "Invalid version: $version"
}

validate_api_url() {
    local url="$1"
    [[ "$url" =~ ^https://[^[:space:]]+$ ]] || fatal "Invalid DOWNLOAD_API_URL: must be HTTPS without whitespace"
    case "$url" in
        https://download.svc.ui.com/*) ;;
        *) fatal "Invalid DOWNLOAD_API_URL host: $url" ;;
    esac
}

# Local decision only: no registry access.
resolve_promote_latest_intent() {
    local promote

    case "$PROMOTE_LATEST" in
        true)
            promote=true
            ;;
        false)
            promote=false
            ;;
        auto)
            if [[ "$PINNED_BUILD_INPUT" == "true" ]]; then
                promote=false
            else
                promote=true
            fi
            ;;
        *)
            fatal "Invalid PROMOTE_LATEST: $PROMOTE_LATEST (expected: auto, true, false)"
            ;;
    esac

    printf '%s\n' "$promote"
}

validate_installer_url() {
    local url="$1"
    local label="$2"
    local host

    [[ "$url" =~ ^https://[^[:space:]]+$ ]] || fatal "Invalid $label URL: must be HTTPS without whitespace"

    host="${url#https://}"
    host="${host%%/*}"
    # Reject userinfo component (e.g. https://ui.com@evil.example/path)
    # which could bypass the allowlist via credential-in-URL tricks.
    [[ "$host" == *@* ]] && fatal "Invalid $label URL: userinfo not allowed"
    host="${host%%:*}"

    case "$host" in
        ui.com|dl.ui.com|fw-download.ubnt.com)
            ;;
        *.ui.com)
            [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.ui\.com$ ]] || \
                fatal "Invalid $label URL host: $host"
            ;;
        *)
            fatal "Invalid $label URL host: $host"
            ;;
    esac
}

init_host_arch() {
    local uname_arch
    uname_arch="$(uname -m)"

    case "$uname_arch" in
        x86_64|amd64) HOST_ARCH="amd64" ;;
        aarch64|arm64) HOST_ARCH="arm64" ;;
        *) fatal "Unsupported host architecture: $uname_arch" ;;
    esac
}

# Check if a binfmt_misc entry is registered and enabled.
# Defined at top level so it is not re-declared on every can_emulate_arch call.
binfmt_enabled() {
    local entry="$1"
    [[ -f "$entry" ]] || return 1
    grep -q '^enabled$' "$entry"
}

# Check if QEMU/binfmt is available for cross-architecture builds
can_emulate_arch() {
    local target_arch="$1"
    
    # Native architecture always works
    [[ "$target_arch" == "$HOST_ARCH" ]] && return 0
    
    # Check binfmt_misc for the target architecture
    local binfmt_path="/proc/sys/fs/binfmt_misc"

    if [[ -d "$binfmt_path" ]]; then
        case "$target_arch" in
            arm64|aarch64)
                binfmt_enabled "$binfmt_path/qemu-aarch64" && return 0
                ;;
            amd64|x86_64)
                binfmt_enabled "$binfmt_path/qemu-x86_64" && return 0
                ;;
        esac
    fi
    
    return 1
}

init_host_arch

# URL CONFIGURATION

fetch_urls_from_api() {
    log "Fetching latest URLs from Ubiquiti API..."
    local response latest_row requested_version resolved_version
    requested_version="$VERSION"
    response=$(curl --fail --silent --show-error --location --max-redirs 0 \
        --proto '=https' --proto-redir '=https' \
        --connect-timeout 10 \
        --max-time 30 \
        --retry 3 \
        --retry-all-errors \
        "$DOWNLOAD_API_URL") || {
        error "Failed to fetch from API (curl exit: $?)"
        return 1
    }

    if ! jq -e '.downloads | type == "array"' >/dev/null <<< "$response"; then
        fatal "Unexpected API response: downloads array missing"
    fi
    
    latest_row=$(
        jq -r --arg requested_version "$requested_version" '
          .downloads
          | map(select(
              (.name | test("Linux.*(x64|arm64)"; "i"))
              and ($requested_version == "" or .version == $requested_version)
            ))
          | group_by(.version)
          | map({
              version: .[0].version,
              x64: (map(select(.name | test("Linux.*x64"; "i")))[0].file_url // ""),
              arm64: (map(select(.name | test("Linux.*arm64"; "i")))[0].file_url // "")
            })
          | .[]
          | [.version, .x64, .arm64]
          | @tsv
        ' <<< "$response" | sort -t $'\t' -k1,1V | tail -1
    )

    if [[ -z "$latest_row" ]]; then
        if [[ -n "$requested_version" ]]; then
            fatal "No complete amd64/arm64 Linux release found for requested version $requested_version"
        fi
        fatal "No complete amd64/arm64 Linux release found"
    fi

    resolved_version="${latest_row%%$'\t'*}"
    latest_row="${latest_row#*$'\t'}"
    amd64_url="${latest_row%%$'\t'*}"
    arm64_url="${latest_row#*$'\t'}"
    [[ -n "$amd64_url" && -n "$arm64_url" ]] \
        || fatal "Release ${resolved_version} is missing an amd64 or arm64 installer"
    if [[ -n "$requested_version" && "$resolved_version" != "$requested_version" ]]; then
        fatal "Resolved API version does not match requested version: $resolved_version vs $requested_version"
    fi
    VERSION="$resolved_version"

    validate_version "$VERSION"
    validate_installer_url "$amd64_url" "amd64"
    validate_installer_url "$arm64_url" "arm64"

    log "Found x64 URL: $amd64_url"
    log "Found arm64 URL: $arm64_url"
}

load_config() {
    # Use environment variables if set, otherwise fetch from API
    amd64_url="${UNIFI_OS_URL_X64:-}"
    arm64_url="${UNIFI_OS_URL_ARM64:-}"

    validate_api_url "$DOWNLOAD_API_URL"
    
    if [[ -z "$amd64_url" && -z "$arm64_url" ]]; then
        fetch_urls_from_api || fatal "Failed to fetch URLs from API"
    fi

    if [[ -n "$amd64_url" ]]; then
        local amd64_version
        amd64_version="$(extract_version_from_url "$amd64_url")"
        if [[ -z "$VERSION" ]]; then
            VERSION="$amd64_version"
        elif [[ "$VERSION" != "$amd64_version" ]]; then
            fatal "VERSION does not match amd64 installer URL: $VERSION vs $amd64_version"
        fi
    fi

    if [[ -n "$arm64_url" ]]; then
        local arm64_version
        arm64_version="$(extract_version_from_url "$arm64_url")"
        if [[ -z "$VERSION" ]]; then
            VERSION="$arm64_version"
        elif [[ "$VERSION" != "$arm64_version" ]]; then
            fatal "VERSION does not match arm64 installer URL: $VERSION vs $arm64_version"
        fi
    fi

    [[ -n "$VERSION" ]] || fatal "Could not determine version"
    validate_version "$VERSION"

    if [[ -n "$amd64_url" ]]; then
        validate_installer_url "$amd64_url" "amd64"
    fi

    if [[ -n "$arm64_url" ]]; then
        validate_installer_url "$arm64_url" "arm64"
    fi

    IFS=',' read -r -a requested_platforms <<<"$PLATFORMS"
    
    log "Version: $VERSION"
    log "Platforms: ${requested_platforms[*]}"
}

validate_requested_platforms() {
    for platform in "${requested_platforms[@]}"; do
        local requested_arch="${platform#linux/}"
        case "$requested_arch" in
            amd64)
                [[ -n "$amd64_url" ]] || fatal "amd64 URL not available"
                ;;
            arm64)
                [[ -n "$arm64_url" ]] || fatal "arm64 URL not available - set UNIFI_OS_URL_ARM64"
                ;;
            *)
                fatal "Unsupported platform: ${platform}. Supported: linux/amd64, linux/arm64"
                ;;
        esac
        
        # Check cross-architecture emulation
        if [[ "$requested_arch" != "$HOST_ARCH" ]]; then
            if ! can_emulate_arch "$requested_arch"; then
                fatal "Cannot build for $requested_arch on $HOST_ARCH host - QEMU not available.
Install QEMU with: docker run --privileged --rm tonistiigi/binfmt --install all"
            fi
            warn "Cross-architecture build: $requested_arch on $HOST_ARCH (using QEMU emulation)"
        fi
    done
}

installer_url_for_arch() {
    local arch="$1"
    case "$arch" in
        amd64) printf '%s\n' "$amd64_url" ;;
        arm64) printf '%s\n' "$arm64_url" ;;
        *) fatal "Unsupported architecture: $arch" ;;
    esac
}

# PHASE 1: BUILD EXTRACTOR IMAGE

build_extractor_image() {
    local arch="$1"
    local __out="$2"
    local extractor_image_tag="uos-extractor:${VERSION}-${arch}"

    log "Phase 1: Building extractor image for linux/${arch}"
    
    # Use DOCKER_DEFAULT_PLATFORM as additional safeguard for buildx
    if ! DOCKER_DEFAULT_PLATFORM="linux/${arch}" docker build \
        --platform "linux/${arch}" \
        --pull \
        --file "${REPO_ROOT}/docker/Dockerfile.extractor" \
        --tag "$extractor_image_tag" \
        "$REPO_ROOT" >&2; then
        fatal "Failed to build extractor image"
    fi

    printf -v "$__out" '%s' "$extractor_image_tag"
}

# PHASE 2: RUN EXTRACTION (STATE-AWARE)

run_extraction() {
    local arch="$1"
    local installer_url="$2"
    local extractor_tag="$3"
    local __out="$4"
    local container_name="uos-extract-${arch}-$$"
    local output_dir

    output_dir="$(mktemp -d "${BUILD_ARTIFACTS_DIR}/extract-${arch}.XXXXXX")" \
        || fatal "Could not create an isolated extraction directory for ${arch}"

    cleanup_containers+=("$container_name")

    log "Phase 2: Running extractor container (state-aware monitoring)"
    log "  Container: $container_name"
    log "  Output: $output_dir"

    # Start container WITHOUT --rm so we can inspect it on failure
    docker run -d \
        --platform "linux/${arch}" \
        --name "$container_name" \
        --env "UOS_INSTALLER_URL=${installer_url}" \
        --privileged \
        --cgroupns=host \
        --tmpfs /run:exec \
        --tmpfs /run/lock \
        --tmpfs /tmp:exec \
        --tmpfs /var/tmp:exec \
        -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
        -v "${output_dir}:/output" \
        "$extractor_tag" >&2

    # Monitor container state
    local timeout_seconds=1800  # 30 minutes max
    local poll_interval=5
    local mon_started=$SECONDS
    local mon_deadline=$(( SECONDS + timeout_seconds ))
    local next_progress=$(( SECONDS + 30 ))
    local last_log_lines=""
    local current_state=""
    local success=false

    log "Monitoring extraction (timeout: ${timeout_seconds}s)..."

    while (( SECONDS < mon_deadline )); do
        current_state=$(get_container_state "$container_name")

        case "$current_state" in
            running)
                # Check if extraction completed - file must exist AND be stable
                if [[ -f "${output_dir}/uosserver.tar" ]]; then
                    local current_size prev_size prev_size2
                    current_size=$(stat -c%s "${output_dir}/uosserver.tar" 2>/dev/null || echo "0")
                    
                    # Wait for file to stop growing (handles repair/repack phase).
                    # No manual clock bookkeeping needed: the loop deadline is
                    # measured against $SECONDS, so these sleeps count themselves.
                    sleep 3
                    prev_size=$current_size
                    current_size=$(stat -c%s "${output_dir}/uosserver.tar" 2>/dev/null || echo "0")
                    
                    sleep 3
                    prev_size2=$current_size
                    current_size=$(stat -c%s "${output_dir}/uosserver.tar" 2>/dev/null || echo "0")
                    
                    if (( current_size == prev_size && current_size == prev_size2 && current_size > MIN_TAR_SIZE_MB * 1024 * 1024 )); then
                        # Prefer a sentinel file written by the extraction script
                        # over log-tail parsing: the sentinel is reliable even when
                        # the container logs more than a few lines after completion.
                        if [[ -f "${output_dir}/.extraction-done" ]]; then
                            log "Extraction artifact found while container running (size stable at $((current_size / 1024 / 1024))MB)"
                            success=true
                            break
                        else
                            diag "Tar stable but extraction sentinel not present yet"
                        fi
                    elif (( current_size > 0 )); then
                        diag "Tar file exists but still growing: $((current_size / 1024 / 1024))MB"
                    fi
                fi

                # Show progress every 30 seconds. Driven by a deadline rather
                # than `elapsed % 30`: wall-clock time advances in uneven steps,
                # so a modulo test would skip most of its trigger points.
                if (( SECONDS >= next_progress )); then
                    next_progress=$(( SECONDS + 30 ))
                    local new_logs
                    new_logs=$(timeout 15 docker logs --tail 5 "$container_name" 2>&1 || true)
                    if [[ "$new_logs" != "$last_log_lines" ]]; then
                        diag "Progress ($(( SECONDS - mon_started ))s): $(echo "$new_logs" | tail -1 | head -c 200)"
                        last_log_lines="$new_logs"
                    fi
                fi
                ;;

            exited)
                local exit_code oom_killed
                exit_code=$(get_container_exit_code "$container_name")
                oom_killed=$(get_container_oom_killed "$container_name")

                if [[ "$oom_killed" == "true" ]]; then
                    error "Container was OOM killed!"
                    print_container_state "$container_name"
                    preserve_failure "$container_name" "$arch" "extraction" "OOM killed" "$output_dir"
                    fatal "Extraction failed: container ran out of memory"
                fi

                if (( exit_code == 0 )); then
                    log "Container exited successfully (exit code 0)"
                    if [[ -f "${output_dir}/.extraction-done" ]]; then
                        success=true
                    else
                        preserve_failure "$container_name" "$arch" "extraction" "Container exited successfully without publishing the extraction sentinel" "$output_dir"
                        fatal "Extraction failed: container exited without publishing the completion sentinel"
                    fi
                else
                    warn "Container exited with code $exit_code"
                    # Check if we got the artifact despite non-zero exit
                    if [[ -f "${output_dir}/uosserver.tar" && -f "${output_dir}/.extraction-done" ]]; then
                        log "Extraction artifact found despite non-zero exit code (expected behavior)"
                        success=true
                    else
                        print_container_state "$container_name"
                        # Dump container logs directly to stderr for immediate CI visibility
                        # (preserve_failure saves them to files, but CI output is checked first)
                        warn "--- Container output (last 50 lines) ---"
                        timeout 15 docker logs --tail 50 "$container_name" >&2 2>&1 || true
                        warn "--- End container output ---"
                        preserve_failure "$container_name" "$arch" "extraction" "Exited with code $exit_code, no complete artifact" "$output_dir"
                        fatal "Extraction failed: container exited with code $exit_code and no uosserver.tar"
                    fi
                fi
                break
                ;;

            dead)
                error "Container is dead (docker daemon issue)"
                print_container_state "$container_name"
                preserve_failure "$container_name" "$arch" "extraction" "Container dead" "$output_dir"
                fatal "Extraction failed: container entered dead state"
                ;;

            missing)
                error "Container disappeared unexpectedly"
                preserve_failure "$container_name" "$arch" "extraction" "Container missing" "$output_dir"
                fatal "Extraction failed: container no longer exists"
                ;;

            *)
                diag "Container state: $current_state (waiting...)"
                ;;
        esac

        sleep "$poll_interval"
    done

    # Timeout check
    if [[ "$success" != "true" ]]; then
        error "Extraction timed out after ${timeout_seconds}s"
        print_container_state "$container_name"
        preserve_failure "$container_name" "$arch" "extraction" "Timeout after ${timeout_seconds}s" "$output_dir"
        
        # Stop the container for cleanup
        timeout 30 docker stop -t 10 "$container_name" >/dev/null 2>&1 || true
        fatal "Extraction failed: timeout"
    fi

    # Validate artifact
    if [[ ! -f "${output_dir}/uosserver.tar" || ! -f "${output_dir}/.extraction-done" ]]; then
        error "Extraction completed but artifact missing"
        preserve_failure "$container_name" "$arch" "extraction" "No complete extraction artifact after completion" "$output_dir"
        fatal "Extraction failed: uosserver.tar or completion sentinel not found"
    fi

    local tar_size
    tar_size=$(stat -c%s "${output_dir}/uosserver.tar" 2>/dev/null || echo "0")
    local tar_size_mb=$((tar_size / 1024 / 1024))
    
    if (( tar_size_mb < MIN_TAR_SIZE_MB )); then
        error "Extracted image is too small: ${tar_size_mb}MB (minimum: ${MIN_TAR_SIZE_MB}MB, typical: >1500MB)"
        error "This usually means the image import was not complete"
        preserve_failure "$container_name" "$arch" "extraction" "Image too small: ${tar_size_mb}MB" "$output_dir"
        fatal "Extraction failed: incomplete image (${tar_size_mb}MB)"
    elif (( tar_size_mb < 1000 )); then
        warn "Extracted image is smaller than expected: ${tar_size_mb}MB (typical: >1500MB)"
    fi

    log "Extraction successful: ${output_dir}/uosserver.tar (${tar_size_mb}MB)"

    # Cleanup container and remove from cleanup array
    # (Container no longer needed for failure analysis)
    timeout 30 docker rm -f "$container_name" >/dev/null 2>&1 || true
    remove_from_cleanup "$container_name"

    printf -v "$__out" '%s' "${output_dir}/uosserver.tar"
}

# PHASE 3: LOAD EXTRACTED IMAGE

load_extracted_image() {
    local arch="$1"
    local tar_path="$2"
    local __out="$3"
    local target_tag="uosserver:${VERSION}-${arch}"

    log "Phase 3: Loading extracted image into Docker"

    # Validate tar file before loading
    if [[ ! -f "$tar_path" ]]; then
        fatal "Tar file does not exist: $tar_path"
    fi
    
    local tar_size_mb
    tar_size_mb=$(($(stat -c%s "$tar_path") / 1024 / 1024))
    diag "Tar file size: ${tar_size_mb}MB"
    
    # Check tar format (docker-archive vs OCI)
    diag "Tar contents (top-level):"
    tar -tf "$tar_path" 2>/dev/null | grep -v '/' | head -10 || true
    
    # docker-archive format should have manifest.json (with or without a ./ prefix)
    local tar_listing
    tar_listing=$(tar -tf "$tar_path" 2>&1) || {
        diag "$tar_listing"
        fatal "Could not read tar archive: $tar_path"
    }
    if ! grep -qE '^(\./)?manifest\.json$' <<< "$tar_listing"; then
        diag "Full tar listing:"
        head -30 <<< "$tar_listing" >&2
        fatal "Tar is not in docker-archive format (missing manifest.json)"
    fi

    # Load the image
    local load_output
    load_output=$(docker load -i "$tar_path" 2>&1) || {
        echo "$load_output" >&2
        diag "Tar structure for debugging:"
        tar -tvf "$tar_path" 2>/dev/null | head -20 || true
        fatal "docker load failed"
    }
    echo "$load_output" >&2

    # The identity comes only from docker load's own report; several or no
    # images in the archive are refused instead of guessed.
    local -a loaded_refs=()
    mapfile -t loaded_refs < <(sed -nE 's/^Loaded image( ID)?: (.+)$/\2/p' <<< "$load_output")
    if (( ${#loaded_refs[@]} != 1 )); then
        fatal "Expected exactly one image from docker load, got ${#loaded_refs[@]}: ${loaded_refs[*]:-none}"
    fi
    local loaded_ref="${loaded_refs[0]}"
    diag "Loaded image reported by docker load: $loaded_ref"
    if [[ "$loaded_ref" != "$target_tag" ]]; then
        docker tag "$loaded_ref" "$target_tag" || \
            fatal "Failed to tag $loaded_ref as $target_tag"
    fi

    # Verify
    if ! docker image inspect "$target_tag" >/dev/null 2>&1; then
        fatal "Image tagging failed: $target_tag does not exist"
    fi

    local image_size
    image_size=$(docker image inspect --format '{{.Size}}' "$target_tag" 2>/dev/null || echo "0")
    log "Loaded image: $target_tag ($((image_size / 1024 / 1024))MB)"

    printf -v "$__out" '%s' "$target_tag"
}

# PHASE 4: BUILD RUNTIME IMAGE

build_runtime_image() {
    local arch="$1"
    local uosserver_tag="$2"
    local __out="$3"
    local runtime_image_tag="${IMAGE_NAME}:${VERSION}-${arch}"

    [[ -n "$uosserver_tag" ]] || fatal "UOSSERVER_IMAGE must be set"
    [[ -n "$VERSION" && "$VERSION" != "dev" ]] || fatal "APP_VERSION must be a real release version"

    log "Phase 4: Building runtime image for linux/${arch}"

    # Use 'docker buildx build --builder default' to use the standard Docker builder
    # instead of any buildx container-driver builder (which can't see local images).
    # Don't use --pull since uosserver is a locally loaded image, not from a registry.
    if ! DOCKER_DEFAULT_PLATFORM="linux/${arch}" docker buildx build \
        --builder default \
        --platform "linux/${arch}" \
        --load \
        --file "${REPO_ROOT}/docker/Dockerfile.runtime" \
        --tag "$runtime_image_tag" \
        --build-arg "UOSSERVER_IMAGE=${uosserver_tag}" \
        --build-arg "APP_VERSION=${VERSION}" \
        --build-arg "BUILD_DATE=${BUILD_DATE}" \
        --build-arg "VCS_REF=${VCS_REF}" \
        --build-context "diagnostics-pyz=${DIAGNOSTICS_PYZ_DIR}" \
        "$REPO_ROOT" >&2; then
        fatal "Failed to build runtime image"
    fi

    local image_size
    image_size=$(docker image inspect --format '{{.Size}}' "$runtime_image_tag" 2>/dev/null || echo "0")
    log "Built runtime image: $runtime_image_tag ($((image_size / 1024 / 1024))MB)"

    arch_image_tags+=("$runtime_image_tag")
    printf -v "$__out" '%s' "$runtime_image_tag"
}

tag_local_aliases() {
    local source_tag="$1"

    # Generic aliases are only unambiguous for single-platform builds.
    if (( ${#requested_platforms[@]} != 1 )); then
        return 0
    fi

    local version_tag="${IMAGE_NAME}:${VERSION}"
    docker tag "$source_tag" "$version_tag" || fatal "Failed to tag $source_tag as $version_tag"

    # Local alias only: build.sh never pushes latest, so no registry lookup is needed here.
    local promote_latest
    promote_latest="$(resolve_promote_latest_intent)" || exit 1
    if [[ "$promote_latest" == "true" ]]; then
        local latest_tag="${IMAGE_NAME}:latest"
        docker tag "$source_tag" "$latest_tag" || fatal "Failed to tag $source_tag as $latest_tag"
        log "Tagged local aliases: $version_tag, $latest_tag"
    else
        log "Tagged local alias: $version_tag (latest skipped — promote_latest=$promote_latest)"
    fi
}

# PHASE 5: VALIDATE RUNTIME IMAGE

# Poll the release gate until it opens or the wall-clock deadline passes. The gate combines the
# in-container `healthcheck` with probes from the host and names no UniFi unit, port or cluster.
# Any check that is not OK, UNKNOWN included, keeps it closed.
wait_for_gate() {
    local container_name="$1" arch="$2" phase="$3" timeout_s="$4"
    local started=$SECONDS
    local deadline=$(( SECONDS + timeout_s ))
    local interval=2 next_progress=$(( SECONDS + 30 ))
    local state hc_out hc_rc hc_summary ip checks decision entry id detail
    local -a results

    while true; do
        state=$(get_container_state "$container_name")
        if [[ "$state" != "running" ]]; then
            error "Container exited during validation (${phase})"
            print_container_state "$container_name"
            preserve_failure "$container_name" "$arch" "validation" "Container exited (${phase}): $state"
            fatal "Validation failed: container exited (${phase})"
        fi

        hc_rc=0
        hc_out=$(timeout 30 docker exec "$container_name" healthcheck 2>&1) || hc_rc=$?
        hc_summary="$(gate_healthcheck_summary "$hc_rc" "$hc_out")"
        ip=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$container_name" 2>/dev/null || true)
        checks="${hc_out}"$'\n'"$(gate_host_probes "$ip")"
        mapfile -t results < <(gate_parse_checks "$checks" "${GATE_CONTAINER_IDS[@]}" "${GATE_HOST_IDS[@]}")
        results+=("${GATE_SUMMARY_ID}=${hc_summary%% *}")

        if decision=$(gate_decide "${results[@]}"); then
            log "  ✓ Release gate open (${phase}, $(( SECONDS - started ))s)"
            return 0
        fi

        if (( SECONDS >= deadline )); then
            for entry in "${results[@]}"; do
                [[ "${entry#*=}" == "OK" ]] && continue
                id="${entry%%=*}"
                detail="$(gate_detail "$checks" "$id")"
                [[ "$id" == "$GATE_SUMMARY_ID" ]] && detail="${hc_summary#* }"
                warn "  ✗ ${id}: ${entry#*=} — ${detail:-no result}"
            done
            printf '%s\n' "$hc_out" >&2
            preserve_failure "$container_name" "$arch" "validation" "Release gate closed (${phase}): ${decision#CLOSED }"
            fatal "Validation failed: release gate closed after ${timeout_s}s (${phase}): ${decision#CLOSED }"
        fi

        if (( SECONDS >= next_progress )); then
            log "  … release gate still closed (${phase}, $(( SECONDS - started ))s of ${timeout_s}s); blocking:"
            while IFS= read -r detail; do
                log "      ${detail}"
            done < <(gate_blocking_lines "$checks" "$hc_summary" "${results[@]}")
            next_progress=$(( SECONDS + 30 ))
        fi

        sleep "$interval"
        interval=$(( interval * 2 ))
        (( interval > 30 )) && interval=30
    done
}

# Mirrors docker-compose.yaml: the volume targets (minus the cgroup mount) and the tmpfs set.
# tests/release-gate-regression.sh fails when either list drifts from the compose file.
COMPOSE_VOLUME_TARGETS=(
    /persistent
    /var/log
    /data
    /srv
    /var/lib/unifi
    /var/lib/postgresql
    /var/lib/mongodb
    /etc/rabbitmq/ssl
)
COMPOSE_TMPFS=(
    "/run:exec"
    "/run/lock"
    "/tmp:exec"
    "/var/opt/unifi/tmp:size=64m"
)
# RFC 5737 documentation address: exercises the system_ip persistence without a real host IP.
VALIDATION_SYSTEM_IP="192.0.2.10"

# Host directory name for a container path, e.g. /var/lib/unifi -> var-lib-unifi.
compose_dir_name() {
    local target="${1#/}"
    printf '%s' "${target//\//-}"
}

# Remove the root-owned mount directories through the image, then the base directory.
remove_compose_dirs() {
    [[ -n "$COMPOSE_BASE_DIR" && -d "$COMPOSE_BASE_DIR" ]] || return 0
    if [[ -n "$COMPOSE_CLEANUP_IMAGE" ]]; then
        timeout 120 docker run --rm --entrypoint /bin/sh \
            -v "${COMPOSE_BASE_DIR}:/cleanup" "$COMPOSE_CLEANUP_IMAGE" \
            -c 'rm -rf /cleanup/* /cleanup/.[!.]*' >/dev/null 2>&1 \
            || warn "  Could not remove validation mount directories via the image"
    fi
    rm -rf "$COMPOSE_BASE_DIR" 2>/dev/null \
        || warn "  Could not remove $COMPOSE_BASE_DIR"
    COMPOSE_BASE_DIR=""
}

# Start a validation container with the compose mounts. The same arguments serve the first
# container and the recreated one, so only the container itself is new.
# Note: --privileged is NOT used for runtime. NET_RAW/NET_ADMIN are the assumed minimal
# capabilities; the verified hard requirement is the rw /sys/fs/cgroup mount.
# No no-new-privileges, as in docker-compose.yaml: ulp-go and the UniFi Network app elevate
# through setuid sudo (e.g. to start mongod), which that flag blocks.
run_validation_container() {
    local container_name="$1" arch="$2" image_tag="$3"
    local -a args=(
        -d
        --name "$container_name"
        --platform "linux/${arch}"
        --cgroupns=host
        --cap-add NET_RAW
        --cap-add NET_ADMIN
        --stop-signal SIGRTMIN+3
        -e "UOS_SYSTEM_IP=${VALIDATION_SYSTEM_IP}"
        -v /sys/fs/cgroup:/sys/fs/cgroup:rw
    )
    local target
    for target in "${COMPOSE_TMPFS[@]}"; do
        args+=(--tmpfs "$target")
    done
    for target in "${COMPOSE_VOLUME_TARGETS[@]}"; do
        args+=(-v "${COMPOSE_BASE_DIR}/$(compose_dir_name "$target"):${target}")
    done

    cleanup_containers+=("$container_name")
    docker run "${args[@]}" "$image_tag" >/dev/null \
        || fatal "Validation failed: could not start container $container_name"

    # Wait for container to be running
    sleep 2
    local state
    state=$(get_container_state "$container_name")
    if [[ "$state" != "running" ]]; then
        error "Validation container failed to start"
        print_container_state "$container_name"
        preserve_failure "$container_name" "$arch" "validation" "Container not running: $state"
        fatal "Validation failed: container state is '$state'"
    fi
}

# Read-only fact from the container; empty output when the command fails.
# Read this boot's shutdown evidence inside the container: the journal, plus PostgreSQL server log
# lines written since PID 1 started. Prints it; fails when the evidence cannot be read.
collect_shutdown_evidence() {
    local container_name="$1"
    timeout 60 docker exec "$container_name" bash -c '
        set -o pipefail
        journalctl -b --no-pager -q 2>&1 | tail -n 50000 || exit 1
        boot="$(date -d "$(ps -o lstart= -p 1)" "+%F %T")" || exit 1
        [[ -n "$boot" ]] || exit 1
        for f in /var/log/postgresql/postgresql-*.log; do
            [[ -r "$f" ]] || continue
            awk -v b="$boot" '"'"'$1 ~ /^[0-9]{4}-/ && ($1 " " $2) >= b'"'"' "$f" || exit 1
        done
    ' 2>/dev/null
}
# A stop that systemd could not finish within the grace leaves an unclean MongoDB or PostgreSQL
# shutdown behind, so a marker in this boot's evidence fails the release. Unreadable evidence closes.
verify_clean_shutdown() {
    local container_name="$1" arch="$2" phase="$3" evidence marker
    if ! evidence="$(collect_shutdown_evidence "$container_name")"; then
        warn "  Could not read the shutdown evidence (${phase})"
        preserve_failure "$container_name" "$arch" "validation" "shutdown evidence unreadable (${phase})"
        fatal "Validation failed: could not read the journal and PostgreSQL logs to prove a clean stop (${phase})"
    fi
    marker="$(gate_unclean_shutdown "$evidence")"
    if [[ -n "$marker" ]]; then
        printf '%s\n' "$evidence" | grep -F -- "$marker" | head -5 >&2
        preserve_failure "$container_name" "$arch" "validation" "unclean shutdown (${phase}): ${marker}"
        fatal "Validation failed: the previous stop was not clean (${phase}): '${marker}' (data-safety failure)"
    fi
    log "  ✓ Clean stop proven: no unclean-shutdown marker in this boot (${phase})"
}
validation_exec() {
    local container_name="$1"; shift
    timeout 30 docker exec "$container_name" "$@" 2>/dev/null || true
}

# Non-gating evidence for the PostgreSQL cluster choice: running instances, cluster config and
# lock files. Output only; no database is queried and the gate is not influenced.
log_postgres_evidence() {
    local container_name="$1" lock
    log "PostgreSQL evidence (non-gating):"
    log "  units: $(validation_exec "$container_name" systemctl list-units 'postgresql@*' --all --no-legend --plain | tr '\n' ';')"
    log "  /etc/default/postgresql: $(validation_exec "$container_name" ls /etc/default/postgresql | tr '\n' ' ')"
    log "  data dirs: $(validation_exec "$container_name" find /var/lib/postgresql -maxdepth 2 -name PG_VERSION | tr '\n' ' ')"
    for lock in $(validation_exec "$container_name" find /var/run/postgresql /run/postgresql -maxdepth 1 -name '.s.PGSQL.*.lock'); do
        log "  lock ${lock}: $(validation_exec "$container_name" sed -n '1,5p' "$lock" | tr '\n' ' ')"
    done
}

# Evidence that must survive a recreate: files the image owns, test markers in mounted paths
# and the database data directories detected as active at runtime. Nothing is written into UniFi
# databases or their data directories; entrypoint log wording does not gate.
PERSISTENCE_MARKER_PATHS=(/persistent/.uos-ci-persistence-marker /data/.uos-ci-persistence-marker)

detect_active_data_dirs() {
    timeout 60 docker exec "$1" bash -c "$(declare -f gate_detect_data_dirs); gate_detect_data_dirs" 2>/dev/null || true
}

# collect_persistence_evidence <container> <marker-path>...: evidence lines for gate_persistence_mismatch.
collect_persistence_evidence() {
    local container_name="$1" path dir engine
    shift
    printf 'uuid=%s\n' "$(validation_exec "$container_name" cat /data/uos_uuid)"
    printf 'system_ip=%s\n' "$(validation_exec "$container_name" grep -m1 '^system_ip=' /data/unifi/data/system.properties)"
    for path in "$@"; do
        printf 'marker:%s=%s\n' "$path" "$(validation_exec "$container_name" cat "$path")"
    done
    while IFS= read -r dir; do
        case "$dir" in
            "") ;;
            "server "*) read -r _ engine _ dir <<<"$dir"; printf 'server=%s %s\n' "$engine" "$dir" ;;
            *) printf 'datadir=%s\n' "$dir" ;;
        esac
    done < <(detect_active_data_dirs "$container_name")
}

# record_persistence_evidence <container> <token>: writes the test markers, one in /persistent, /data
# and the mount root of every active data directory, then prints the evidence.
record_persistence_evidence() {
    local container_name="$1" token="$2" line root path
    local -a markers=("${PERSISTENCE_MARKER_PATHS[@]}")
    while IFS= read -r line; do
        [[ -n "$line" && "$line" != "server "* ]] || continue
        root="$(gate_mount_root "${line#* }" "${COMPOSE_VOLUME_TARGETS[@]}")"
        [[ -n "$root" ]] && markers+=("${root}/.uos-ci-persistence-marker")
    done < <(detect_active_data_dirs "$container_name")
    mapfile -t markers < <(printf '%s\n' "${markers[@]}" | sort -u)
    for path in "${markers[@]}"; do
        timeout 30 docker exec "$container_name" /bin/sh -c "printf '%s\\n' '${token}' > '${path}'" \
            || return 1
    done
    collect_persistence_evidence "$container_name" "${markers[@]}"
}

validate_runtime_image() {
    local arch="$1"
    local image_tag="$2"
    local __out="$3"
    local container_name="uos-validate-${arch}-$$"
    local gate_timeout=480
    # Same grace as stop_grace_period in docker-compose.yaml and --stop-timeout in the Unraid template.
    local validation_stop_timeout=120 validation_stop_outer=150

    log "Phase 5: Validating runtime image"
    log "  Image: $image_tag"
    log "  Container: $container_name"

    ensure_artifacts_dir
    COMPOSE_BASE_DIR="$(mktemp -d /tmp/uos-compose-XXXXXXXX)" \
        || fatal "Could not create the validation mount directory"
    COMPOSE_CLEANUP_IMAGE="$image_tag"
    local target
    for target in "${COMPOSE_VOLUME_TARGETS[@]}"; do
        mkdir -p "${COMPOSE_BASE_DIR}/$(compose_dir_name "$target")"
    done

    run_validation_container "$container_name" "$arch" "$image_tag"

    # --- Check 1: Release gate after first boot ---
    # Functional readiness only: systemd running, web UI over HTTPS, UniFi Network ready,
    # inform port, Network API port. No unit, cluster, database or MongoDB port is named, so
    # an upstream rename cannot block a release, while an unknown result always does.
    log "Check 1/4: Release gate (first boot)..."
    wait_for_gate "$container_name" "$arch" "initial" "$gate_timeout"
    log_postgres_evidence "$container_name"

    # --- Check 2: Diagnostics tool ---
    # diagnostics ships in the image as one zipapp. Only a technical error blocks (no python3
    # >= 3.9, a broken archive, a crash, missing tools, no summary, unparsable count, exit 70)
    # and Failures > 0 block; warnings and UNKNOWN results never do.
    log "Check 2/4: Diagnostics tool..."
    local diag_output="" diag_rc=0 diag_class py_version py_sha help_output
    py_version="$(validation_exec "$container_name" python3 -c 'import sys; print("%d.%d" % sys.version_info[:2])')"
    if ! gate_python_version_ok "$py_version"; then
        preserve_failure "$container_name" "$arch" "validation" "python3 >= 3.9 missing in the image (found '${py_version}')"
        fatal "Validation failed: python3 >= 3.9 is required in the image for diagnostics (found '${py_version:-none}')"
    fi
    log "  ✓ python3 ${py_version} present"
    py_sha="$(validation_exec "$container_name" python3 -c 'import hashlib; print(hashlib.sha256(open("/usr/local/bin/diagnostics", "rb").read()).hexdigest())')"
    if [[ "$py_sha" != "$DIAGNOSTICS_PYZ_SHA" ]]; then
        preserve_failure "$container_name" "$arch" "validation" "diagnostics archive differs from the one built by build.sh"
        fatal "Validation failed: /usr/local/bin/diagnostics (${py_sha:-unreadable}) is not the archive built for this run (${DIAGNOSTICS_PYZ_SHA})"
    fi
    help_output="$(timeout 30 docker exec "$container_name" diagnostics --help 2>&1)" || {
        printf '%s\n' "$help_output" >&2
        preserve_failure "$container_name" "$arch" "validation" "diagnostics --help failed"
        fatal "Validation failed: diagnostics --help does not run from the archive"
    }
    [[ "$help_output" == usage:* ]] || {
        printf '%s\n' "$help_output" >&2
        preserve_failure "$container_name" "$arch" "validation" "diagnostics --help printed no usage"
        fatal "Validation failed: diagnostics --help printed no usage text"
    }
    log "  ✓ diagnostics --help runs from the archive (sha256 ${py_sha:0:12})"
    diag_output=$(timeout 120 docker exec "$container_name" diagnostics 2>&1) || diag_rc=$?
    diag_class="$(gate_classify_diagnostics "$diag_rc" "$diag_output")"

    if [[ "$diag_class" != ok\ * ]]; then
        printf '%s\n' "$diag_output" >&2
        preserve_failure "$container_name" "$arch" "validation" "diagnostics technical error: ${diag_class#error }"
        fatal "Validation failed: diagnostics technical error (${diag_class#error })"
    fi

    local diag_failures diag_warnings
    read -r _ diag_failures diag_warnings <<<"$diag_class"
    printf '%s\n' "$diag_output" >&2
    if (( diag_failures > 0 )); then
        preserve_failure "$container_name" "$arch" "validation" "diagnostics reported ${diag_failures} failure(s)"
        fatal "Validation failed: diagnostics reported ${diag_failures} failure(s)"
    fi
    log "  ✓ diagnostics ran end-to-end (${diag_failures} failure(s), ${diag_warnings} warning(s); warnings and UNKNOWN results do not block)"

    # --- Check 3: Restart test ---
    # The gate must open again after a stop/start cycle (proves persistent state).
    log "Check 3/4: Restart test..."
    if ! timeout "$validation_stop_outer" docker stop -t "$validation_stop_timeout" "$container_name" >/dev/null 2>&1; then
        preserve_failure "$container_name" "$arch" "validation" "docker stop failed during restart test"
        fatal "Validation failed: could not stop container for restart test"
    fi
    sleep 2
    if ! docker start "$container_name" >/dev/null 2>&1; then
        preserve_failure "$container_name" "$arch" "validation" "docker start failed during restart test"
        fatal "Validation failed: could not restart container"
    fi
    sleep 10  # Give systemd time to reinitialize

    wait_for_gate "$container_name" "$arch" "after-restart" "$gate_timeout"
    verify_clean_shutdown "$container_name" "$arch" "after-restart"

    # --- Check 4: Persistence across container recreate ---
    # Like `docker compose up -d` after the image was pulled: the container is removed and a
    # NEW one starts on the same mounts. The state must survive and the gate must open again.
    log "Check 4/4: Persistence across container recreate..."
    local token evidence_before evidence_after mismatch
    local -a markers
    token="uos-ci-$(od -An -N12 -tx1 /dev/urandom | tr -d ' \n')"
    evidence_before=$(record_persistence_evidence "$container_name" "$token") \
        || fatal "Validation failed: could not write the persistence marker"

    if ! timeout "$validation_stop_outer" docker stop -t "$validation_stop_timeout" "$container_name" >/dev/null 2>&1; then
        preserve_failure "$container_name" "$arch" "validation" "docker stop failed before recreate"
        fatal "Validation failed: could not stop container for recreate test"
    fi
    timeout 30 docker rm "$container_name" >/dev/null 2>&1 \
        || fatal "Validation failed: could not remove container for recreate test"
    remove_from_cleanup "$container_name"

    container_name="uos-validate-${arch}-recreated-$$"
    log "  Recreated container: $container_name"
    run_validation_container "$container_name" "$arch" "$image_tag"
    wait_for_gate "$container_name" "$arch" "after-recreate" "$gate_timeout"
    verify_clean_shutdown "$container_name" "$arch" "after-recreate"

    mapfile -t markers < <(sed -n 's/^marker:\(.*\)=.*/\1/p' <<<"$evidence_before")
    evidence_after=$(collect_persistence_evidence "$container_name" "${markers[@]}")
    mismatch="$(gate_persistence_mismatch "$evidence_before" "$evidence_after" "$token" "${COMPOSE_VOLUME_TARGETS[@]}")"
    if [[ -n "$mismatch" ]]; then
        preserve_failure "$container_name" "$arch" "validation" "persistence after recreate: ${mismatch}"
        fatal "Validation failed: persistence after recreate: ${mismatch}"
    fi
    log "  ✓ State survived the recreate (uuid, system_ip, test markers, active data directories)"
    log "  Detected database servers and data directories (after the recreate):"
    sed -n 's/^server=/    server /p;s/^datadir=/    datadir /p' <<<"$evidence_after" >&2

    # Show running services summary. Keep this bounded: an unbounded `docker exec systemctl`
    # can hang the CI job.
    log "Running services after validation:"
    timeout 20 docker exec "$container_name" \
        systemctl list-units --type=service --state=running 2>/dev/null \
        | grep -E '^\s*\S+\.service' \
        | head -15 >&2 \
        || warn "  Could not list running services after validation"

    # Cleanup validation container
    timeout 30 docker stop -t 10 "$container_name" >/dev/null 2>&1 || true
    timeout 30 docker rm -f "$container_name" >/dev/null 2>&1 || true
    remove_from_cleanup "$container_name"
    remove_compose_dirs

    log "Validation complete (result: passed)"

    # Return validation result for provenance; a failed gate never gets here.
    printf -v "$__out" '%s' "passed"
}

# BUILD PROVENANCE
# Records build metadata for reproducibility and audit trails

write_build_provenance() {
    local arch="$1"
    local installer_url="$2"
    local image_tag="$3"
    local validation_result="$4"

    ensure_artifacts_dir
    local provenance_file="${BUILD_ARTIFACTS_DIR}/provenance-${VERSION}-${arch}.json"

    # Guard .RepoDigests in the template: `index` on the empty list of a never-pushed image aborts
    # after docker printed a newline, and the `||` fallback would then record "\nlocal-only".
    local image_digest
    image_digest=$(docker image inspect \
        --format '{{if .RepoDigests}}{{index .RepoDigests 0}}{{else}}local-only{{end}}' \
        "$image_tag" 2>/dev/null || echo "local-only")

    local image_size
    image_size=$(docker image inspect --format '{{.Size}}' "$image_tag" 2>/dev/null || echo "0")

    # Get hostname safely
    local build_hostname
    build_hostname=$(hostname 2>/dev/null || echo 'unknown')

    log "Writing build provenance to: $provenance_file"

    # Use jq for safe JSON generation (no escaping issues)
    jq -n \
        --arg version "$VERSION" \
        --arg arch "$arch" \
        --arg image_tag "$image_tag" \
        --arg image_digest "$image_digest" \
        --argjson image_size_bytes "$image_size" \
        --arg built_at "$BUILD_DATE" \
        --arg installer_url "$installer_url" \
        --arg validation_result "$validation_result" \
        --arg script "docker/build.sh" \
        --arg hostname "$build_hostname" \
        '{
            version: $version,
            arch: $arch,
            image_tag: $image_tag,
            image_digest: $image_digest,
            image_size_bytes: $image_size_bytes,
            built_at: $built_at,
            installer_url: $installer_url,
            validation_result: $validation_result,
            capabilities_required: ["NET_ADMIN", "NET_RAW"],
            runtime_mounts_required: ["/sys/fs/cgroup:rw"],
            cgroupns: "host",
            phases_completed: {
                extraction: true,
                load: true,
                runtime_build: true,
                validation: $validation_result
            },
            builder: {
                script: $script,
                hostname: $hostname
            }
        }' > "$provenance_file"
}

# MAIN BUILD FLOW

build_arch_image() {
    local arch="$1"
    local installer_url="$2"

    log "╔══════════════════════════════════════════════════════════════╗"
    log "║  Building for linux/${arch}"
    log "║  Version: ${VERSION}"
    log "╚══════════════════════════════════════════════════════════════╝"

    local extractor_tag uosserver_tar uosserver_tag final_tag
    local output_dir=""

    # Phase 1: Build extractor
    build_extractor_image "$arch" extractor_tag

    # Phase 2: Run extraction
    run_extraction "$arch" "$installer_url" "$extractor_tag" uosserver_tar
    output_dir="${uosserver_tar%/*}"

    # Phase 3: Load image
    load_extracted_image "$arch" "$uosserver_tar" uosserver_tag

    # Phase 4: Build runtime
    build_runtime_image "$arch" "$uosserver_tag" final_tag

    # Phase 5: Validate (optional)
    local validation_result="skipped"
    if [[ "${SKIP_VALIDATION:-false}" != "true" ]]; then
        validate_runtime_image "$arch" "$final_tag" validation_result
    else
        warn "Skipping validation (SKIP_VALIDATION=true)"
    fi
    arch_validation_results+=("$validation_result")
    # The publish job accepts only the image ID recorded here, so a later rebuild cannot slip in.
    if [[ "$validation_result" == "passed" ]]; then
        local gate_image_id
        gate_image_id="$(docker image inspect --format '{{.Id}}' "$final_tag")" \
            || fatal "Could not read the image ID of ${final_tag}"
        gate_result_json "$arch" "$VERSION" "$gate_image_id" "$DIAGNOSTICS_PYZ_SHA" > "${BUILD_ARTIFACTS_DIR}/gate-result-${arch}.json" \
            || fatal "Could not write the gate result for ${arch}"
    fi

    # Unvalidated images keep only their arch tag; release aliases need a validated image.
    if [[ "$validation_result" == "skipped" ]]; then
        warn "Image ${final_tag} was NOT validated; local ${IMAGE_NAME}:${VERSION} and latest aliases are not set"
    else
        tag_local_aliases "$final_tag"
    fi

    # Push if requested; a failed gate has already ended the build.
    if [[ "$PUSH" == "true" ]]; then
        if [[ "$validation_result" == "skipped" ]]; then
            warn "Publishing ${arch} image WITHOUT validation (SKIP_VALIDATION=true)"
        fi
        if [[ "$validation_result" == "passed" ]]; then
            local recorded_id current_id
            recorded_id="$(jq -r '.image_id // empty' "${BUILD_ARTIFACTS_DIR}/gate-result-${arch}.json")"
            current_id="$(docker image inspect --format '{{.Id}}' "$final_tag")" \
                || fatal "Could not read the image ID of ${final_tag}"
            [[ -n "$recorded_id" && "$recorded_id" == "$current_id" ]] \
                || fatal "Refusing to push ${final_tag}: image ${current_id:-<none>} is not the gate-validated ${recorded_id:-<none>}"
        fi
        log "Pushing ${final_tag}"
        docker push "$final_tag" >&2
        local pushed_ref
        pushed_ref="$(docker image inspect --format '{{range .RepoDigests}}{{println .}}{{end}}' "$final_tag" \
            | grep -F "${IMAGE_NAME}@" | head -n 1 || true)"
        [[ -n "$pushed_ref" ]] || fatal "No registry digest recorded for ${final_tag} after the push"
        arch_image_digests+=("$pushed_ref")
    fi

    # Cleanup build artifacts
    log "Cleaning up build artifacts..."
    docker rmi "$extractor_tag" >/dev/null 2>&1 || true
    rm -rf "$output_dir" 2>/dev/null || true

    # Write build provenance for reproducibility tracking
    write_build_provenance "$arch" "$installer_url" "$final_tag" "$validation_result"

    log "╔══════════════════════════════════════════════════════════════╗"
    log "║  Completed linux/${arch}"
    log "╚══════════════════════════════════════════════════════════════╝"
}

# PUBLISH MANIFESTS

publish_manifests() {
    if [[ "$PUSH" != "true" ]]; then
        warn "PUSH=false, skipping remote publish"
        return
    fi

    if (( ${#arch_image_tags[@]} == 0 )); then
        warn "No images were built; skipping publish"
        return
    fi

    if (( ${#arch_validation_results[@]} != ${#arch_image_tags[@]} )); then
        fatal "Validation result tracking mismatch: ${#arch_validation_results[@]} result(s) for ${#arch_image_tags[@]} image(s)"
    fi

    local validation_result
    for validation_result in "${arch_validation_results[@]}"; do
        if [[ "$validation_result" == "skipped" ]]; then
            warn "Publishing manifest for image built WITHOUT validation (SKIP_VALIDATION=true)"
        fi
    done

    if (( ${#arch_image_digests[@]} != ${#arch_image_tags[@]} )); then
        fatal "Digest tracking mismatch: ${#arch_image_digests[@]} digest(s) for ${#arch_image_tags[@]} image(s)"
    fi
    # latest is promoted only by the CI release workflow, from digests that passed the gate on both architectures.
    log "latest is never pushed by build.sh"
    if (( ${#arch_image_tags[@]} == 1 )); then
        log "Publishing single-arch version tag"
        docker tag "${arch_image_tags[0]}" "${IMAGE_NAME}:${VERSION}"
        docker push "${IMAGE_NAME}:${VERSION}"
        return
    fi
    log "Creating multi-arch manifest for ${#arch_image_digests[@]} pushed digests"
    docker manifest rm "${IMAGE_NAME}:${VERSION}" >/dev/null 2>&1 || true
    docker manifest create "${IMAGE_NAME}:${VERSION}" "${arch_image_digests[@]}"
    docker manifest push "${IMAGE_NAME}:${VERSION}" || fatal "Versioned manifest push failed"
    # Note: arch-specific remote tag cleanup (${VERSION}-amd64 etc.) requires
    # the Docker Hub API and is handled exclusively by the CI create-manifest job.
    # build.sh has no Hub credentials and cannot delete remote tags directly.
}

# MAIN

main() {
    require_cmd docker
    require_cmd curl
    require_cmd grep
    require_cmd sed
    require_cmd jq
    require_cmd timeout
    require_cmd mktemp

    [[ "$PUSH" != "true" ]] || fatal "Direct publishing is disabled; use the scanned multi-architecture release workflow."
    gate_publish_allowed "$PUSH" "${SKIP_VALIDATION:-false}" "${ALLOW_UNVALIDATED_PUBLISH:-false}" \
        || fatal "Refusing PUSH=true with SKIP_VALIDATION=true: it would publish unvalidated images. Set ALLOW_UNVALIDATED_PUBLISH=true to override explicitly."
    load_config
    validate_requested_platforms
    # Resolve the artifacts path before the banner prints it.
    ensure_artifacts_dir

    log "╔══════════════════════════════════════════════════════════════╗"
    log "║  UniFi OS Server Build"
    log "║  Version: ${VERSION}"
    log "║  Platforms: ${PLATFORMS}"
    log "║  Push: ${PUSH}"
    log "║  Artifacts: ${BUILD_ARTIFACTS_DIR}"
    log "╚══════════════════════════════════════════════════════════════╝"

    # One archive for every architecture: built once here, so amd64 and arm64 get the same bytes.
    DIAGNOSTICS_PYZ_DIR="${BUILD_ARTIFACTS_DIR}/diagnostics-pyz"
    DIAGNOSTICS_PYZ_SHA="$(build_diagnostics_pyz "$REPO_ROOT" "${DIAGNOSTICS_PYZ_DIR}/diagnostics.pyz")" \
        || fatal "Could not build the diagnostics zipapp"
    log "Diagnostics zipapp: sha256 ${DIAGNOSTICS_PYZ_SHA}"
    for platform in "${requested_platforms[@]}"; do
        local arch="${platform#linux/}"
        local installer_url
        installer_url="$(installer_url_for_arch "$arch")"
        build_arch_image "$arch" "$installer_url"
    done

    publish_manifests

    log "╔══════════════════════════════════════════════════════════════╗"
    log "║  BUILD COMPLETE"
    log "╚══════════════════════════════════════════════════════════════╝"

    if [[ "$PUSH" == "true" ]]; then
        log "Pushed: ${IMAGE_NAME}:${VERSION}"
        log "Skipped: ${IMAGE_NAME}:latest (promoted only by the CI release workflow)"
    else
        log "Local images:"
        for tag in "${arch_image_tags[@]}"; do
            log "  - $tag"
        done
    fi

    # Final image sizes
    log "Image sizes:"
    docker images --format "  {{.Repository}}:{{.Tag}}\t{{.Size}}" | grep -E "^  ${IMAGE_NAME}:" || true
}

print_help() {
    cat <<'EOF'
Build UniFi OS Server by extracting the inner uosserver image from the Ubiquiti installer.

Usage:
    ./build.sh

Environment variables:
    UNIFI_OS_URL_X64           amd64 installer URL (auto-fetched from ui.com if not set)
    UNIFI_OS_URL_ARM64         arm64 installer URL (auto-fetched from ui.com if not set)
    IMAGE_NAME                 Target image name (default: giiibates/unifi-os-server)
    VERSION                    Override version tag (derived from URL if not set)
    PLATFORMS                  Target platforms (default: linux/amd64,linux/arm64)
    PUSH                       Must be false; publishing is owned by the release workflow
    PROMOTE_LATEST             Local latest alias only: auto, true, false (default: auto); build.sh never pushes latest
    SKIP_VALIDATION            Skip runtime validation for local builds (default: false)
    BUILD_ARTIFACTS_DIR        Directory for artifacts (default: a fresh mktemp dir under /tmp/uos-build-*)
    BUILD_DATE                 ISO8601 timestamp for reproducible builds (default: current git commit time, else current time)
    PRESERVE_FAILURE_CONTAINERS  Keep containers on failure for debugging, stopped (default: true)
    EXPORT_FAILURE_FILESYSTEM  Export container filesystem on failure (default: false, can be multi-GB)
    DOWNLOAD_API_URL           Ubiquiti download API endpoint (default: https://download.svc.ui.com/v1/downloads/products/slugs/unifi-os-server)

Architecture:
    Docker Host
    └── Extractor Container (outer)
        └── Podman
            └── uosserver Container (inner)

Build phases:
    1. Build extractor image with Podman and tools
    2. Run extractor to download installer and extract uosserver image
    3. Load extracted image into Docker
    4. Build runtime image that runs systemd directly
    5. Validate runtime image starts correctly
    6. Leave built images locally for the release workflow to scan and publish

Failure handling:
    On any failure, diagnostic artifacts are saved to BUILD_ARTIFACTS_DIR:
    - reason.txt: failure summary
    - inspect.json: docker inspect output
    - stdout.log/stderr.log: container logs
    - filesystem.tar: container filesystem export (only if EXPORT_FAILURE_FILESYSTEM=true)
    - podman-*.txt: inner podman state (if available)
EOF
}

if [[ "${1:-}" == "-h" || "${1:-}" == "--help" ]]; then
    print_help
    exit 0
fi

main "$@"
