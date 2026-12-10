#!/usr/bin/env bash
#
# docker/extract-uosserver.sh
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#

# Runs inside the extractor container to:
# 1. Download and run the Ubiquiti installer.
# 2. Export the extracted uosserver image to /output/uosserver.tar.

# Mirror all output into the host-mounted /output early, so the log usually outlives a failed
# run; lines still buffered in tee can be lost when the container is killed abruptly.
OUTPUT_DIR="/output"
mkdir -p "$OUTPUT_DIR" 2>/dev/null || true
exec > >(tee -a "${OUTPUT_DIR}/extract.log") 2>&1

set -euo pipefail

INSTALLER_PATH="/opt/uos/installer/uos-installer"
MIN_EXPORT_SIZE_MB=500
TEMP_EXTRACT=""
OUTPUT_TAR_TMP=""

log() {
    printf '[extract] %s\n' "$*"
}

error() {
    printf '[extract] ERROR: %s\n' "$*" >&2
    exit 1
}

cleanup() {
    # The installer runs in the background and is only stopped explicitly on the
    # success path. This script is the container's CMD (PID 1), so a stray child
    # dies with the container anyway — but on any early exit (download failure,
    # storage timeout, set -e) it would otherwise keep churning disk I/O until
    # teardown catches up, and the script would not be safe to run outside a
    # container. Stop it deterministically instead.
    if [[ -n "${INSTALLER_PID:-}" ]] && kill -0 "$INSTALLER_PID" 2>/dev/null; then
        kill -TERM "$INSTALLER_PID" 2>/dev/null || true
        sleep 1
        kill -KILL "$INSTALLER_PID" 2>/dev/null || true
    fi
    if [[ -n "$TEMP_EXTRACT" && -d "$TEMP_EXTRACT" ]]; then
        rm -rf "$TEMP_EXTRACT"
    fi
    # Never leave a half-written archive behind under the published name.
    if [[ -n "${OUTPUT_TAR_TMP:-}" && -f "$OUTPUT_TAR_TMP" ]]; then
        rm -f "$OUTPUT_TAR_TMP"
    fi
    # The OCI intermediate is never a deliverable, also not after a failed save.
    if [[ -n "${OCI_TAR:-}" ]]; then
        rm -f "$OCI_TAR"
    fi
}

trap cleanup EXIT

validate_installer_url() {
    local url="$1"
    local host

    # Reject empty, multiline, or whitespace-containing URLs.
    case "$url" in
        ""|*$'\n'*|*$'\r'*|*" "*)
            error "Invalid UOS_INSTALLER_URL"
            ;;
    esac

    [[ "$url" =~ ^https:// ]] || error "UOS_INSTALLER_URL must use https://"

    host="${url#https://}"
    host="${host%%/*}"
    # Reject userinfo component (e.g. https://ui.com@evil.example/path)
    # which could bypass the allowlist via credential-in-URL tricks.
    [[ "$host" == *@* ]] && error "Invalid UOS_INSTALLER_URL: userinfo not allowed"
    host="${host%%:*}"

    case "$host" in
        ui.com|dl.ui.com|fw-download.ubnt.com)
            ;;
        *.ui.com)
            # The case arm enforces the suffix; this regex keeps labels sane.
            [[ "$host" =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]*[a-zA-Z0-9])?\.ui\.com$ ]] || \
                error "Unexpected installer URL host: $host"
            ;;
        *)
            error "Unexpected installer URL host: $host"
            ;;
    esac
}

wait_for_storage_stable() {
    local storage_base="$1"
    local previous_size="${2:-0}"
    local stable_count=0
    local current_size=0

    for (( settle=0; settle < 20; settle+=2 )); do
        current_size=$(du -sm "$storage_base" 2>/dev/null | cut -f1 || echo "0")
        if (( current_size > 1000 && current_size == previous_size )); then
            stable_count=$((stable_count + 1))
            if (( stable_count >= 2 )); then
                log "Storage settled at ${current_size}MB after installer stop"
                return 0
            fi
        else
            stable_count=0
        fi
        previous_size=$current_size
        sleep 2
    done

    log "Storage did not fully settle after installer stop (last size: ${previous_size}MB)"
    return 1
}

[[ -n "${UOS_INSTALLER_URL:-}" ]] || error "UOS_INSTALLER_URL environment variable is required"
validate_installer_url "$UOS_INSTALLER_URL"

[[ -d "$OUTPUT_DIR" ]] || error "Output directory $OUTPUT_DIR is not mounted. Mount it with -v /host/path:/output"

if [[ ! -x "$INSTALLER_PATH" ]]; then
    log "Downloading installer from $UOS_INSTALLER_URL"
    EFFECTIVE_URL="$(curl --fail --silent --show-error --location \
        --proto '=https' --proto-redir '=https' \
        --connect-timeout 10 \
        --max-time 300 \
        --retry 3 \
        --retry-all-errors \
        --write-out '%{url_effective}' \
        -o "$INSTALLER_PATH" \
        "$UOS_INSTALLER_URL")" || error "Installer download failed"
    # The file is executed privileged, so a redirect must not leave the host allowlist.
    if ! (validate_installer_url "$EFFECTIVE_URL"); then
        rm -f "$INSTALLER_PATH"
        error "Installer download was redirected outside the allowlist: $EFFECTIVE_URL"
    fi
    chmod +x "$INSTALLER_PATH"
fi

log "Running installer (expect it to fail at container startup)..."
"$INSTALLER_PATH" --non-interactive --force-install >> "${OUTPUT_DIR}/installer.log" 2>&1 &
INSTALLER_PID=$!
log "Installer started (PID: $INSTALLER_PID) — output: ${OUTPUT_DIR}/installer.log"

log "Waiting for podman storage to be created..."
STORAGE_PATHS=(
    "/home/uosserver/.local/share/containers/storage"
    "/var/lib/containers/storage"
    "/root/.local/share/containers/storage"
)

STORAGE_BASE=""
for (( wait_storage=0; wait_storage < 120; wait_storage+=5 )); do
    for path in "${STORAGE_PATHS[@]}"; do
        if [[ -d "$path/overlay-images" ]]; then
            STORAGE_BASE="$path"
            break 2
        fi
    done

    STORAGE_BASE=$(find /home -maxdepth 4 -path '*/containers/storage/overlay-images' -type d 2>/dev/null \
        | sort | head -1 | sed 's|/overlay-images$||' || true)
    [[ -n "$STORAGE_BASE" ]] && break

    if ! kill -0 "$INSTALLER_PID" 2>/dev/null; then
        log "Installer exited before storage was found"
        break
    fi

    sleep 5
done

if [[ -z "$STORAGE_BASE" || ! -d "$STORAGE_BASE" ]]; then
    log "Podman storage locations searched:"
    for path in "${STORAGE_PATHS[@]}"; do
        ls -la "$path" 2>/dev/null || echo "  $path: not found"
    done
    log "Home directory contents:"
    ls -la /home/ 2>/dev/null || true
    wait "$INSTALLER_PID" 2>/dev/null || true
    error "Podman storage not found"
fi

log "Using podman storage: $STORAGE_BASE"
log "Polling for uosserver image (parallel to installer)..."

IMAGE_FOUND=false
PREV_SIZE=0
STABLE_COUNT=0
MAX_WAIT=300
IMAGE_NAME=""

for (( waited=0; waited < MAX_WAIT; waited+=5 )); do
    IMAGE_NAME=$(podman --root "$STORAGE_BASE" images --format "{{.Repository}}:{{.Tag}}" 2>/dev/null | grep -E '(^|/)uosserver:' | head -1 || true)

    if [[ -n "$IMAGE_NAME" ]]; then
        STORAGE_SIZE=$(du -sm "$STORAGE_BASE" 2>/dev/null | cut -f1 || echo "0")
        log "Found image: $IMAGE_NAME (storage: ${STORAGE_SIZE}MB)"

        if (( STORAGE_SIZE > 1000 && STORAGE_SIZE == PREV_SIZE )); then
            STABLE_COUNT=$((STABLE_COUNT + 1))
            if (( STABLE_COUNT >= 3 )); then
                log "Image found and storage stable at ${STORAGE_SIZE}MB"
                IMAGE_FOUND=true
                log "Terminating installer (image acquired)..."
                kill -TERM "$INSTALLER_PID" 2>/dev/null || true
                sleep 2
                kill -KILL "$INSTALLER_PID" 2>/dev/null || true
                wait_for_storage_stable "$STORAGE_BASE" "$STORAGE_SIZE" || true
                break
            fi
        else
            STABLE_COUNT=0
        fi
        PREV_SIZE=$STORAGE_SIZE
    else
        if (( waited % 30 == 0 )); then
            log "Waiting for uosserver image... (${waited}s/${MAX_WAIT}s)"
            podman --root "$STORAGE_BASE" images 2>/dev/null || true
        fi
    fi

    if ! kill -0 "$INSTALLER_PID" 2>/dev/null; then
        log "Installer exited - checking if image was created..."
        IMAGE_NAME=$(podman --root "$STORAGE_BASE" images --format "{{.Repository}}:{{.Tag}}" 2>/dev/null | grep -E '(^|/)uosserver:' | head -1 || true)
        if [[ -n "$IMAGE_NAME" ]]; then
            log "Found image after installer exit: $IMAGE_NAME"
            IMAGE_FOUND=true
        fi
        break
    fi

    sleep 5
done

wait "$INSTALLER_PID" 2>/dev/null || true

if [[ "$IMAGE_FOUND" != "true" ]]; then
    log "ERROR: uosserver image not found after ${MAX_WAIT}s"
    log "Available images:"
    podman --root "$STORAGE_BASE" images 2>/dev/null || true
    log "Active podman processes:"
    ps aux | grep -E '[p]odman' || true
    log "Storage contents:"
    ls -la "$STORAGE_BASE/" 2>/dev/null || true
    error "Installer did not produce uosserver image"
fi

log "Stopping any installer-started containers..."
podman --root "$STORAGE_BASE" ps -q 2>/dev/null | xargs -r podman --root "$STORAGE_BASE" stop -t 5 2>/dev/null || true
pkill -TERM -f 'podman.*run' 2>/dev/null || true
sleep 3

IMAGE_SIZE=$(podman --root "$STORAGE_BASE" images --format "{{.Size}}" "$IMAGE_NAME" 2>/dev/null || echo "unknown")
log "Image size: $IMAGE_SIZE"

FINAL_TAR="${OUTPUT_DIR}/uosserver.tar"
# Publish atomically. Everything below writes, size-checks and (if needed) repairs
# the archive under a .tmp name in the same directory; a single same-filesystem
# rename at the very end makes it visible under the published name. The build
# monitor polls for that name, so it can never catch a truncated or mid-repair
# archive — and a crashed run leaves no misleading uosserver.tar behind.
OUTPUT_TAR_TMP="${FINAL_TAR}.tmp"
OUTPUT_TAR="$OUTPUT_TAR_TMP"
OCI_TAR="${OUTPUT_DIR}/uosserver-oci.tar"
log "Exporting image to $FINAL_TAR (this may take a while)..."

log "Saving image as OCI format first..."
if timeout 900 podman --root "$STORAGE_BASE" save --format oci-archive -o "$OCI_TAR" "$IMAGE_NAME"; then
    log "OCI archive created, converting to docker-archive with skopeo..."
    SIMPLE_IMAGE_NAME="uosserver:extracted"
    if timeout 900 skopeo copy "oci-archive:$OCI_TAR" "docker-archive:$OUTPUT_TAR:$SIMPLE_IMAGE_NAME"; then
        log "skopeo conversion succeeded"
        rm -f "$OCI_TAR"
    else
        log "skopeo conversion failed, falling back to podman save"
        rm -f "$OCI_TAR"
        timeout 900 podman --root "$STORAGE_BASE" save --format docker-archive -o "$OUTPUT_TAR" "$IMAGE_NAME"
    fi
else
    log "OCI save failed, trying direct docker-archive..."
    rm -f "$OCI_TAR"
    timeout 900 podman --root "$STORAGE_BASE" save --format docker-archive -o "$OUTPUT_TAR" "$IMAGE_NAME"
fi

TAR_SIZE=$(stat -c%s "$OUTPUT_TAR" 2>/dev/null || echo "0")
TAR_SIZE_MB=$((TAR_SIZE / 1024 / 1024))
log "Exported tar size: ${TAR_SIZE_MB}MB"

if (( TAR_SIZE_MB < MIN_EXPORT_SIZE_MB )); then
    log "ERROR: Exported image is too small (${TAR_SIZE_MB}MB, expected >=${MIN_EXPORT_SIZE_MB}MB)"
    log "Tar contents:"
    tar -tvf "$OUTPUT_TAR" 2>/dev/null | head -20 || true
    log "This usually means the image import was not complete."
    log "Storage directory size: $(du -sh "$STORAGE_BASE" 2>/dev/null || echo 'unknown')"
    error "Image export failed - incomplete image"
fi

log "Verifying tar archive format..."
ARCHIVE_FILES=$(tar -tf "$OUTPUT_TAR" 2>/dev/null | head -20 || true)
echo "$ARCHIVE_FILES"

if ! tar -tf "$OUTPUT_TAR" 2>/dev/null | grep -E '^(\./)?repositories$' >/dev/null; then
    log "WARNING: Archive missing repositories file - attempting repair"

    TEMP_EXTRACT=$(mktemp -d)

    log "Extracting archive for repair (this may take a minute on arm64)..."
    if ! timeout 600 tar -xf "$OUTPUT_TAR" -C "$TEMP_EXTRACT"; then
        log "ERROR: Failed to extract archive for repair"
        rm -rf "$TEMP_EXTRACT"
        TEMP_EXTRACT=""
        error "Archive extraction failed"
    fi

    log "Extracted archive contents:"
    ls -la "$TEMP_EXTRACT"

    if [[ -f "$TEMP_EXTRACT/manifest.json" && ! -f "$TEMP_EXTRACT/repositories" ]]; then
        log "Creating repositories file from manifest.json for compatibility"
        REPO_TAG=$(jq -r '.[0].RepoTags[0] // empty' "$TEMP_EXTRACT/manifest.json" 2>/dev/null || true)
        if [[ -n "$REPO_TAG" ]]; then
            REPO_NAME="${REPO_TAG%%:*}"
            TAG_NAME="${REPO_TAG##*:}"
            CONFIG_FILE=$(jq -r '.[0].Config // empty' "$TEMP_EXTRACT/manifest.json" 2>/dev/null || true)
            if [[ -n "$CONFIG_FILE" ]]; then
                LAYER_ID="${CONFIG_FILE%.json}"
                LAYER_ID="${LAYER_ID#sha256:}"
                printf '{"%s":{"%s":"%s"}}\n' "$REPO_NAME" "$TAG_NAME" "$LAYER_ID" > "$TEMP_EXTRACT/repositories"
                log "Created repositories file: $(cat "$TEMP_EXTRACT/repositories")"

                REPACKED_TAR="${OUTPUT_TAR}.repacked"
                log "Repacking archive (this may take a minute on arm64)..."
                # Name entries without a ./ prefix so strict consumers find manifest.json
                repack_entries=()
                for repack_path in "$TEMP_EXTRACT"/* "$TEMP_EXTRACT"/.[!.]*; do
                    [[ -e "$repack_path" || -L "$repack_path" ]] && repack_entries+=("${repack_path##*/}")
                done
                if timeout 600 tar -cf "$REPACKED_TAR" -C "$TEMP_EXTRACT" -- "${repack_entries[@]}"; then
                    sync
                    mv -f "$REPACKED_TAR" "$OUTPUT_TAR"
                    sync
                    TAR_SIZE_MB=$(stat -c%s "$OUTPUT_TAR" 2>/dev/null | awk '{printf "%.0f", $1/1024/1024}')
                    log "Repacked archive: ${TAR_SIZE_MB}MB"
                else
                    rm -f "$REPACKED_TAR"
                    log "ERROR: Repack failed, keeping original archive"
                fi
            else
                log "ERROR: Could not parse Config from manifest.json"
            fi
        else
            log "ERROR: Could not parse RepoTags from manifest.json"
        fi
    elif [[ ! -f "$TEMP_EXTRACT/manifest.json" ]]; then
        log "ERROR: Archive has no manifest.json - not a valid docker-archive!"
    fi

    rm -rf "$TEMP_EXTRACT"
    TEMP_EXTRACT=""
fi

log "Final archive verification:"
tar -tf "$OUTPUT_TAR" 2>/dev/null | grep -E '^(\./)?(manifest\.json|repositories|[a-f0-9]+\.json|[a-f0-9]+/layer\.tar)' | head -10 || true

FINAL_LISTING=$(tar -tf "$OUTPUT_TAR" 2>&1) || error "Could not read staged archive: $FINAL_LISTING"
grep -qE '^(\./)?manifest\.json$' <<< "$FINAL_LISTING" \
    || error "Staged archive has no manifest.json - refusing to publish"

# Everything above validated the staged archive — publish it under the name the
# build monitor watches. Same directory, so this is a rename, not a copy.
sync
mv -f "$OUTPUT_TAR" "$FINAL_TAR"
OUTPUT_TAR="$FINAL_TAR"
OUTPUT_TAR_TMP=""

echo "$IMAGE_NAME" > "${OUTPUT_DIR}/image-tag.txt"

# Write a sentinel file AFTER the tar is fully written and synced.
# The build monitor polls for this file instead of parsing log output,
# which is more reliable when the container logs more lines after completion.
sync
touch "${OUTPUT_DIR}/.extraction-done"

log "Extraction complete!"
log "Image exported to: $OUTPUT_TAR"
log "Image tag: $IMAGE_NAME"
