#!/usr/bin/env bash
#
# docker/uos-legacy-guard.sh
# Copyright (C) 2026 Gill-Bates http://github.com/Gill-Bates
#
# Refuses startup when independent UniFi 5 database directories remain in the mounted data.
# This file is sourced before the entrypoint writes configuration or starts services.

UOS_LG_MONGO_LEGACY=/var/lib/mongodb
UOS_LG_MONGO_TARGET=/data/unifi/data/db
UOS_LG_EX_REFUSED=69

_uos_lg_has_wiredtiger() {
    local file
    for file in "$1"/WiredTiger "$1"/WiredTiger.turtle "$1"/_mdb_catalog.wt "$1"/*.wt; do
        [ -f "$file" ] && return 0
    done
    return 1
}

# uos_legacy_findings <root>: prints database paths found in the UniFi 5 layout.
uos_legacy_findings() {
    local root="$1" var_lib mongo_dir target_dir pg_root pg_versions dir relative major name data_dir legacy_real data_real
    var_lib="$root/var/lib"
    if [ -e "$var_lib" ] || [ -L "$var_lib" ]; then
        if [ ! -d "$var_lib" ] || [ ! -r "$var_lib" ] || [ ! -x "$var_lib" ]; then
            printf 'ERROR cannot inspect %s\n' /var/lib
            return 0
        fi
    else
        return 0
    fi

    mongo_dir="$root$UOS_LG_MONGO_LEGACY"
    target_dir="$root$UOS_LG_MONGO_TARGET"
    if [ -e "$mongo_dir" ] || [ -L "$mongo_dir" ]; then
        if [ ! -d "$mongo_dir" ] || [ ! -r "$mongo_dir" ] || [ ! -x "$mongo_dir" ]; then
            printf 'ERROR cannot inspect %s\n' "$UOS_LG_MONGO_LEGACY"
        elif _uos_lg_has_wiredtiger "$mongo_dir"; then
            if [ -d "$target_dir" ]; then
                local mongo_real target_real
                if ! mongo_real="$(realpath -e "$mongo_dir" 2>/dev/null)" || ! target_real="$(realpath -e "$target_dir" 2>/dev/null)"; then
                    printf 'ERROR cannot resolve database paths %s and %s\n' "$UOS_LG_MONGO_LEGACY" "$UOS_LG_MONGO_TARGET"
                elif [ "$mongo_real" != "$target_real" ]; then
                    printf 'FINDING mongodb %s\n' "$UOS_LG_MONGO_LEGACY"
                fi
            else
                printf 'FINDING mongodb %s\n' "$UOS_LG_MONGO_LEGACY"
            fi
        fi
    fi

    pg_root="$root/var/lib/postgresql"
    if [ -e "$pg_root" ] || [ -L "$pg_root" ]; then
        if [ ! -d "$pg_root" ] || [ ! -r "$pg_root" ] || [ ! -x "$pg_root" ]; then
            printf 'ERROR cannot inspect %s\n' /var/lib/postgresql
        elif ! pg_versions="$(find -L "$pg_root" -mindepth 3 -maxdepth 3 -type f -name PG_VERSION -print 2>/dev/null)"; then
            printf 'ERROR cannot inspect %s\n' /var/lib/postgresql
        else
            while IFS= read -r dir; do
                [ -n "$dir" ] || continue
                dir="${dir%/PG_VERSION}"
                relative="${dir#"$root"}"
                major="$(basename "$(dirname "$dir")")"
                name="$(basename "$dir")"
                [[ "$major" =~ ^[0-9]+(\.[0-9]+)?$ ]] || continue
                [[ "$name" =~ ^[A-Za-z0-9_.-]+$ ]] || continue
                data_dir="$root/data/postgresql/$major/$name/data"
                if [ -d "$data_dir" ]; then
                    if ! legacy_real="$(realpath -e "$dir" 2>/dev/null)" || ! data_real="$(realpath -e "$data_dir" 2>/dev/null)"; then
                        printf 'ERROR cannot resolve database paths %s and %s\n' "$relative" "/data/postgresql/$major/$name/data"
                        continue
                    fi
                    [ "$legacy_real" = "$data_real" ] && continue
                fi
                printf 'FINDING postgresql %s\n' "$relative"
            done <<<"$pg_versions"
        fi
    fi
}

_uos_lg_print_refusal() {
    local line kind path rel moves=""
    log_error "UniFi OS Server cannot safely start with the existing data layout."
    while IFS= read -r line; do
        case "$line" in
            FINDING\ *)
                kind="${line#FINDING }"; kind="${kind%% *}"; path="${line#FINDING $kind }"
                printf '  - Existing %s data: %s\n' "$kind" "$path" >&2
                case "$kind" in
                    mongodb)
                        moves+="  $path -> $UOS_LG_MONGO_TARGET"$'\n'
                        ;;
                    postgresql)
                        rel="${path#/var/lib/postgresql/}"
                        moves+="  $path -> /data/postgresql/$rel/data"$'\n'
                        ;;
                esac
                ;;
            ERROR\ *) printf '  - %s\n' "${line#ERROR }" >&2 ;;
        esac
    done <<<"$1"
    printf '%s\n' \
        "No data was changed." \
        "" \
        "Option 1 (recommended): restore a Network .unf backup into a fresh 6.x installation." \
        "  1. Check the preserved 5.x data for an existing Network .unf backup, including autobackup_*.unf, and copy it outside the data directory." \
        "  2. Start :latest with a separate empty data directory and complete UniFi OS setup." \
        "  3. Restore the .unf in Network Settings, then Control Plane, then Backups." \
        "An existing .unf can be restored without the 5.x image. It contains Network data, not a full OS backup (.unifi)." \
        "If no usable .unf exists, exporting one may require the matching 5.x image and original data; never start 5.x with 6.x data." \
        "See https://github.com/Gill-Bates/unifi-os-server#upgrading-from-5x-to-6x for details." >&2
    if [ -n "$moves" ]; then
        printf '%s\n' \
            "" \
            "Option 2 (manual, unsupported, no warranty): move the old database directories into the 6.x layout." \
            "Stop the container and keep a full copy of the data first. Move each directory; do not leave a copy behind." \
            "The 6.x target must be absent or empty. The paths below are container paths; apply them to the host directories your compose file maps to them." >&2
        printf '%s' "$moves" >&2
        printf '%s\n' \
            "Not verified: database version compatibility (UniFi OS 6.x runs PostgreSQL 14 and its own MongoDB), numeric file owners," \
            "and settings that 5.x kept outside these databases." >&2
    fi
}

# uos_legacy_guard <root>: returns 69 when legacy data is found or cannot be inspected; skipped for 5.x images.
uos_legacy_guard() {
    local findings
    # A 5.x image keeps its databases in the legacy layout itself; only 6.x images need protection from it.
    if [[ "${UOS_SERVER_VERSION:-}" =~ ^([0-9]+)\. ]] && (( 10#${BASH_REMATCH[1]} < 6 )); then
        return 0
    fi
    findings="$(uos_legacy_findings "$1")" || return "$UOS_LG_EX_REFUSED"
    if [ -n "$findings" ]; then
        _uos_lg_print_refusal "$findings"
        return "$UOS_LG_EX_REFUSED"
    fi
    return 0
}
