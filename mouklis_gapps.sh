#!/system/bin/sh
# MouklisOS Google Services Installer / Status Manager
# Version 4.3.1-r5 - r4 smart installer + planned reboot markers for Diagnostics Lifecycle V3.
#
# MouklisOS does not ship Google application binaries. This helper only processes
# a user-selected or launcher-downloaded compatible Android 13 x86_64 GApps package.
# Package wrappers/layouts are normalized into one Mouklis payload before the existing
# guarded early-boot overlay activation in bootable/aaropa/initrd/scripts/6-mouklis-gapps
# before Android /init starts.

INSTALLER_VERSION="4.3.1-r5"
TEMP_ZIP="/sdcard/mouklis_gapps.zip"
BASE_DIR="/data/local/mouklis/gapps"
PAYLOAD_DIR="$BASE_DIR/payload"
PAYLOAD_NEW="$BASE_DIR/payload.new"
PRODUCT_UPPER="$PAYLOAD_DIR/product"
SYSTEM_EXT_UPPER="$PAYLOAD_DIR/system_ext"
WORK_DIR="$BASE_DIR/work"
STAGING_DIR="/data/local/tmp/mouklis_gapps_extract"
MARKER_FILE="$BASE_DIR/installed.ok"
INFO_FILE="$BASE_DIR/package.info"
HASH_FILE="$BASE_DIR/package.sha256"
LOG_FILE="$BASE_DIR/installer.log"
ACTIVATION_PENDING="$BASE_DIR/activation.pending"
BOOT_ATTEMPTED="$BASE_DIR/boot_attempted"
ACTIVE_MARKER="$BASE_DIR/active.ok"
DISABLED_MARKER="$BASE_DIR/disabled_after_failed_boot"
DEGRADED_MARKER="$BASE_DIR/degraded.status"
REMOVE_PENDING="$BASE_DIR/remove.pending"
REMOVAL_IN_PROGRESS="$BASE_DIR/removal.in_progress"
REMOVAL_BOOT_ATTEMPTED="$BASE_DIR/removal.boot_attempted"
REMOVAL_BACKUP="$BASE_DIR/payload.removal-backup"
REMOVAL_FAILED="$BASE_DIR/removal_failed.status"
LITE_EXTRACT_DIR="/data/local/tmp/mouklis_gapps_lite"
ARCHIVE_LIST="$BASE_DIR/archive.list"
EXPECTED_ARCH="x86_64"
EXPECTED_API="33"
PACKAGE_FAMILY="unknown"
PACKAGE_SOURCE_ROOT=""
PACKAGE_ARCH=""
PACKAGE_API=""
PACKAGE_VERSION=""
PACKAGE_DATE=""
CURRENT_REQUEST_TOKEN=""
CURRENT_OPERATION_SOURCE="unknown"
# The LiteGapps package used by MouklisOS contains a statically linked x86_64 xz
# helper. We never execute an arbitrary helper from a user ZIP. This exact binary
# is allowed only when its SHA-256 matches the extractor from the verified
# AUTO-LiteGapps-x86_64-13.0-20240224-official.zip package.
KNOWN_LITE_XZ_SHA256="46655dce7801df6c03028e307cc5ae26ed4f2ef4f73096a86de51abe8d5e7d3f"
TRUSTED_LITE_XZ=""
OPERATION_REPORT="$BASE_DIR/last_operation.txt"
OPERATION_TMP="$BASE_DIR/last_operation.txt.new"
OPERATION_EXPORT_DIR="/data/media/0/MouklisDiagnostics"
OPERATION_EXPORT="$OPERATION_EXPORT_DIR/latest_gapps_operation.txt"
OPERATION_EXPORT_TMP="$OPERATION_EXPORT_DIR/latest_gapps_operation.txt.new"
DIAGNOSTICS_DIR="/data/local/mouklis/diagnostics"
PLANNED_REBOOT_MARKER="$DIAGNOSTICS_DIR/planned_reboot_current.info"
PLANNED_REBOOT_TMP="$DIAGNOSTICS_DIR/planned_reboot_current.info.new"

record_planned_reboot() {
    local reason="$1"
    local operation="$2"
    local detail="$3"
    local boot_id uptime_seconds

    mkdir -p "$DIAGNOSTICS_DIR" >/dev/null 2>&1 || {
        log "WARNING: Unable to create Diagnostics directory for planned reboot marker."
        return 1
    }

    boot_id=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)
    uptime_seconds=$(awk '{print $1}' /proc/uptime 2>/dev/null | head -n 1)

    {
        echo "type=planned_reboot"
        echo "reason=${reason:-unknown}"
        echo "initiator=mouklis_gapps"
        echo "operation=${operation:-unknown}"
        echo "installer_version=$INSTALLER_VERSION"
        echo "request_token=${CURRENT_REQUEST_TOKEN:-unknown}"
        echo "source=${CURRENT_OPERATION_SOURCE:-unknown}"
        echo "requested_epoch=$(date +%s 2>/dev/null)"
        echo "requested=$(date '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null)"
        echo "boot_id=${boot_id:-unknown}"
        echo "uptime_seconds=${uptime_seconds:-unknown}"
        echo "boot_completed=$(getprop sys.boot_completed 2>/dev/null)"
        echo "gapps_state=$(getprop persist.sys.mouklis.gapps_state 2>/dev/null)"
        echo "gapps_status=$(getprop sys.mouklis.gapps_status 2>/dev/null)"
        [ -n "$detail" ] && echo "detail=$detail"
    } >"$PLANNED_REBOOT_TMP" 2>/dev/null || return 1

    chmod 0644 "$PLANNED_REBOOT_TMP" >/dev/null 2>&1 || :
    mv -f "$PLANNED_REBOOT_TMP" "$PLANNED_REBOOT_MARKER" >/dev/null 2>&1 || return 1
    chmod 0644 "$PLANNED_REBOOT_MARKER" >/dev/null 2>&1 || :
    sync
    return 0
}

clear_planned_reboot_marker() {
    rm -f "$PLANNED_REBOOT_TMP" "$PLANNED_REBOOT_MARKER" >/dev/null 2>&1 || :
}

publish_operation_report() {
    [ -f "$OPERATION_REPORT" ] || return 0

    mkdir -p "$OPERATION_EXPORT_DIR" >/dev/null 2>&1 || return 0
    rm -f "$OPERATION_EXPORT_TMP"
    cp "$OPERATION_REPORT" "$OPERATION_EXPORT_TMP" >/dev/null 2>&1 || return 0
    chown 1023:1023 "$OPERATION_EXPORT_TMP" >/dev/null 2>&1 || :
    chmod 0664 "$OPERATION_EXPORT_TMP" >/dev/null 2>&1 || :
    mv -f "$OPERATION_EXPORT_TMP" "$OPERATION_EXPORT" >/dev/null 2>&1 || return 0
    chown 1023:1023 "$OPERATION_EXPORT" >/dev/null 2>&1 || :
    chmod 0664 "$OPERATION_EXPORT" >/dev/null 2>&1 || :
    restorecon -F "$OPERATION_EXPORT" >/dev/null 2>&1 || :
}

operation_event() {
    local stage="$1"
    local message="$2"
    local now

    now=$(date '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null)
    setprop sys.mouklis.gapps_stage "$stage"
    if [ -f "$OPERATION_REPORT" ]; then
        printf '%s | %-18s | %s\n' "${now:-unknown-time}" "$stage" "$message" >>"$OPERATION_REPORT" 2>/dev/null || :
        publish_operation_report
    fi
}

operation_begin() {
    local operation="$1"
    local zip_size selinux_state

    : >"$OPERATION_TMP" || return 0
    if [ -f "$TEMP_ZIP" ]; then
        zip_size=$(wc -c <"$TEMP_ZIP" 2>/dev/null | tr -d ' ')
    else
        zip_size=""
    fi
    selinux_state=$(getenforce 2>/dev/null)

    {
        echo "MouklisOS Google Services Operation Report"
        echo "Installer version: $INSTALLER_VERSION"
        echo "Operation: ${operation:-unknown}"
        echo "Request token: ${CURRENT_REQUEST_TOKEN:-unknown}"
        echo "Source: ${CURRENT_OPERATION_SOURCE:-unknown}"
        echo "Started epoch: $(date +%s 2>/dev/null)"
        echo "Started: $(date '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null)"
        if [ "$operation" = "install" ]; then
            echo "ZIP: $TEMP_ZIP"
            echo "ZIP size bytes: ${zip_size:-unknown}"
        fi
        echo "SELinux at operation start: ${selinux_state:-unknown}"
        echo
        echo "Capabilities:"
        echo "  unzip: $(command -v unzip 2>/dev/null || echo MISSING)"
        echo "  tar: $(command -v tar 2>/dev/null || echo MISSING)"
        echo "  toybox: $(command -v toybox 2>/dev/null || echo MISSING)"
        echo "  xzcat: $(command -v xzcat 2>/dev/null || echo MISSING)"
        echo "  overlayfs: $(grep -qw overlay /proc/filesystems 2>/dev/null && echo AVAILABLE || echo NOT_LISTED)"
        echo
        echo "Timeline:"
    } >>"$OPERATION_TMP"

    mv -f "$OPERATION_TMP" "$OPERATION_REPORT" >/dev/null 2>&1 || :
    chmod 0644 "$OPERATION_REPORT" >/dev/null 2>&1 || :
    publish_operation_report
}

operation_finish() {
    local result="$1"
    local message="$2"

    [ -f "$OPERATION_REPORT" ] || return 0
    {
        echo
        echo "Result: $result"
        echo "Finished epoch: $(date +%s 2>/dev/null)"
        echo "Finished: $(date '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null)"
        [ -n "$message" ] && echo "Detail: $message"
        [ -n "$PACKAGE_FAMILY" ] && echo "Package family: $PACKAGE_FAMILY"
        [ -n "$PACKAGE_ARCH" ] && echo "Package architecture: $PACKAGE_ARCH"
        [ -n "$PACKAGE_API" ] && echo "Package API: $PACKAGE_API"
        [ -n "$PACKAGE_VERSION" ] && echo "Package version: $PACKAGE_VERSION"
        [ -n "$PACKAGE_DATE" ] && echo "Package date: $PACKAGE_DATE"
    } >>"$OPERATION_REPORT"
    publish_operation_report
}

set_install_stage() {
    local stage="$1"
    local message="$2"
    set_state "$stage"
    operation_event "$stage" "$message"
}

log() {
    local msg="MOUKLIS_GAPPS: $1"
    echo "$msg" > /dev/kmsg 2>/dev/null
    if [ -d "$BASE_DIR" ]; then
        echo "$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null) $msg" >> "$LOG_FILE" 2>/dev/null
    fi
}

set_state() {
    setprop persist.sys.mouklis.gapps_state "$1"
    setprop sys.mouklis.gapps_status "$1"
}

set_error() {
    setprop sys.mouklis.gapps_error "$(echo "$1" | tr '\n' ' ' | cut -c1-160)"
}

clear_error() {
    setprop sys.mouklis.gapps_error ""
}

cleanup_staging() {
    rm -rf "$STAGING_DIR" "$LITE_EXTRACT_DIR"
    rm -f "$ARCHIVE_LIST"
}

prepare_our_directories() {
    mkdir -p "$BASE_DIR" "$WORK_DIR" || return 1
    chmod 0755 /data/local/mouklis "$BASE_DIR" "$WORK_DIR" 2>/dev/null
}

fail_install() {
    local reason="$1"
    log "ERROR: $reason"
    set_error "$reason"
    set_state "error"
    setprop sys.mouklis.gapps_stage "error"
    operation_event "error" "$reason"
    operation_finish "ERROR" "$reason"
    cleanup_staging
    rm -rf "$PAYLOAD_NEW"
    return 1
}

ensure_overlayfs_available() {
    grep -qw overlay /proc/filesystems 2>/dev/null && return 0
    modprobe overlay >/dev/null 2>&1
    grep -qw overlay /proc/filesystems 2>/dev/null && return 0
    return 1
}

run_overlay_self_test() {
    local test_root="$BASE_DIR/.overlay_test"

    rm -rf "$test_root"
    mkdir -p "$test_root/lower" "$test_root/upper" "$test_root/work" "$test_root/merged" || return 1
    echo "mouklis-overlay-test" > "$test_root/lower/health.txt" || return 1

    mount -t overlay overlay \
        -o "lowerdir=$test_root/lower,upperdir=$test_root/upper,workdir=$test_root/work" \
        "$test_root/merged" >/dev/null 2>&1 || {
        rm -rf "$test_root"
        return 1
    }

    if [ ! -f "$test_root/merged/health.txt" ]; then
        umount "$test_root/merged" >/dev/null 2>&1
        rm -rf "$test_root"
        return 1
    fi

    umount "$test_root/merged" >/dev/null 2>&1
    rm -rf "$test_root"
    return 0
}

read_prop_file_value() {
    local file="$1"
    local key="$2"
    [ -f "$file" ] || return 1
    grep -m1 "^${key}=" "$file" 2>/dev/null | cut -d= -f2- | tr -d '\r'
}

validate_member_list_file() {
    local list_file="$1"
    [ -s "$list_file" ] || return 1

    if grep -Eq '(^/|(^|/)\.\.(/|$))' "$list_file" 2>/dev/null; then
        return 1
    fi
    return 0
}

list_zip_members() {
    rm -f "$ARCHIVE_LIST"
    if unzip -Z1 "$TEMP_ZIP" >"$ARCHIVE_LIST" 2>/dev/null; then
        validate_member_list_file "$ARCHIVE_LIST"
        return $?
    fi

    # Fallback for unzip builds without -Z1. The fourth column of the normal
    # listing is the member path after the three header lines.
    unzip -l "$TEMP_ZIP" 2>/dev/null | awk 'NR > 3 && $4 != "" && $4 != "Name" { print $4 }' \
        | sed '/^--------$/d' >"$ARCHIVE_LIST"
    validate_member_list_file "$ARCHIVE_LIST"
}

prepare_hash_pinned_lite_xz() {
    local archive="$1"
    local candidate="$STAGING_DIR/bin/x86_64/xz"
    local actual

    TRUSTED_LITE_XZ=""

    [ -f "$candidate" ] || {
        operation_event "xz-fallback" "LiteGapps bundled x86_64 xz helper is not present."
        return 1
    }

    command -v sha256sum >/dev/null 2>&1 || {
        operation_event "xz-fallback" "sha256sum is unavailable, so the external LiteGapps xz helper will not be executed."
        return 1
    }

    actual=$(sha256sum "$candidate" 2>/dev/null | awk '{print $1}')
    if [ -z "$actual" ] || [ "$actual" != "$KNOWN_LITE_XZ_SHA256" ]; then
        operation_event "xz-fallback" "LiteGapps bundled xz helper hash did not match the MouklisOS allow-list; refusing to execute it."
        return 1
    fi

    chmod 0700 "$candidate" 2>/dev/null || {
        operation_event "xz-fallback" "Hash-pinned LiteGapps xz helper could not be made executable."
        return 1
    }

    if ! "$candidate" -t "$archive" >/dev/null 2>&1; then
        operation_event "xz-fallback" "Hash-pinned LiteGapps xz helper reported a corrupt XZ payload."
        return 1
    fi

    TRUSTED_LITE_XZ="$candidate"
    operation_event "xz-fallback" "Using the hash-pinned LiteGapps x86_64 xz helper; SHA-256 matched the MouklisOS allow-list."
    return 0
}

list_xz_tar_members() {
    local archive="$1"
    local list_file="$2"
    rm -f "$list_file"
    TRUSTED_LITE_XZ=""

    if command -v tar >/dev/null 2>&1 && tar -tJf "$archive" >"$list_file" 2>/dev/null; then
        operation_event "xz-capability" "System tar supports -J for XZ archives."
        validate_member_list_file "$list_file"
        return $?
    fi

    if command -v toybox >/dev/null 2>&1 && toybox tar -tJf "$archive" >"$list_file" 2>/dev/null; then
        operation_event "xz-capability" "Toybox tar supports -J for XZ archives."
        validate_member_list_file "$list_file"
        return $?
    fi

    if command -v xzcat >/dev/null 2>&1 && command -v tar >/dev/null 2>&1; then
        if xzcat "$archive" 2>/dev/null | tar -tf - >"$list_file" 2>/dev/null; then
            operation_event "xz-capability" "Using trusted system xzcat | tar fallback."
            validate_member_list_file "$list_file"
            return $?
        fi
    fi

    if command -v toybox >/dev/null 2>&1; then
        if toybox xzcat "$archive" 2>/dev/null | toybox tar -tf - >"$list_file" 2>/dev/null; then
            operation_event "xz-capability" "Using Toybox xzcat | tar fallback."
            validate_member_list_file "$list_file"
            return $?
        fi
    fi

    # Bliss/Android builds can expose tar while omitting a working xzcat helper.
    # LiteGapps itself ships a static x86_64 xz binary. Use it only after an exact
    # SHA-256 allow-list match; tar itself remains system-owned.
    if prepare_hash_pinned_lite_xz "$archive"; then
        if command -v tar >/dev/null 2>&1; then
            if "$TRUSTED_LITE_XZ" -dc "$archive" 2>/dev/null | tar -tf - >"$list_file" 2>/dev/null; then
                validate_member_list_file "$list_file"
                return $?
            fi
        fi
        if command -v toybox >/dev/null 2>&1; then
            if "$TRUSTED_LITE_XZ" -dc "$archive" 2>/dev/null | toybox tar -tf - >"$list_file" 2>/dev/null; then
                validate_member_list_file "$list_file"
                return $?
            fi
        fi
    fi

    operation_event "xz-capability" "No safe XZ/TAR extraction path succeeded."
    return 1
}

extract_xz_tar_safely() {
    local archive="$1"
    local destination="$2"
    local list_file="$BASE_DIR/lite-archive.list"

    list_xz_tar_members "$archive" "$list_file" || return 1
    mkdir -p "$destination" || return 1

    if command -v tar >/dev/null 2>&1 && tar -xJf "$archive" -C "$destination" >/dev/null 2>&1; then
        rm -f "$list_file"
        return 0
    fi

    if command -v toybox >/dev/null 2>&1 && toybox tar -xJf "$archive" -C "$destination" >/dev/null 2>&1; then
        rm -f "$list_file"
        return 0
    fi

    if command -v xzcat >/dev/null 2>&1 && command -v tar >/dev/null 2>&1; then
        if xzcat "$archive" 2>/dev/null | tar -xf - -C "$destination" >/dev/null 2>&1; then
            rm -f "$list_file"
            return 0
        fi
    fi

    if command -v toybox >/dev/null 2>&1; then
        if toybox xzcat "$archive" 2>/dev/null | toybox tar -xf - -C "$destination" >/dev/null 2>&1; then
            rm -f "$list_file"
            return 0
        fi
    fi

    if [ -n "$TRUSTED_LITE_XZ" ] && [ -x "$TRUSTED_LITE_XZ" ]; then
        if command -v tar >/dev/null 2>&1; then
            if "$TRUSTED_LITE_XZ" -dc "$archive" 2>/dev/null | tar -xf - -C "$destination" >/dev/null 2>&1; then
                operation_event "xz-extract" "LiteGapps payload extracted with hash-pinned xz + system tar."
                rm -f "$list_file"
                return 0
            fi
        fi
        if command -v toybox >/dev/null 2>&1; then
            if "$TRUSTED_LITE_XZ" -dc "$archive" 2>/dev/null | toybox tar -xf - -C "$destination" >/dev/null 2>&1; then
                operation_event "xz-extract" "LiteGapps payload extracted with hash-pinned xz + Toybox tar."
                rm -f "$list_file"
                return 0
            fi
        fi
    fi

    rm -f "$list_file"
    return 1
}

find_direct_system_root() {
    local candidate

    if [ -d "$STAGING_DIR/system/product" ] && [ -d "$STAGING_DIR/system/system_ext" ]; then
        echo "$STAGING_DIR/system"
        return 0
    fi

    # Support an outer wrapper directory without assuming its name. The package
    # still has to preserve Android's product/system_ext partition structure.
    for candidate in $(find "$STAGING_DIR" -type d -path '*/system/product' 2>/dev/null | head -n 8); do
        candidate=${candidate%/product}
        if [ -d "$candidate/product" ] && [ -d "$candidate/system_ext" ]; then
            echo "$candidate"
            return 0
        fi
    done

    return 1
}

detect_mindthegapps() {
    local root arch api
    root=$(find_direct_system_root) || return 1

    arch=$(read_prop_file_value "$STAGING_DIR/build.prop" arch)
    api=$(read_prop_file_value "$STAGING_DIR/build.prop" version)
    [ -n "$api" ] || api=$(read_prop_file_value "$STAGING_DIR/build.prop" api)

    if [ -n "$arch" ] && [ "$arch" != "$EXPECTED_ARCH" ]; then
        fail_install "Unsupported architecture: $arch. Expected: $EXPECTED_ARCH."
        return 2
    fi
    if [ -n "$api" ] && [ "$api" != "$EXPECTED_API" ]; then
        fail_install "Unsupported Android API: $api. Expected: Android 13 / API $EXPECTED_API."
        return 2
    fi

    PACKAGE_FAMILY="MindTheGapps-compatible"
    PACKAGE_SOURCE_ROOT="$root"
    PACKAGE_ARCH=${arch:-$EXPECTED_ARCH}
    PACKAGE_API=${api:-$EXPECTED_API}
    PACKAGE_VERSION=$(read_prop_file_value "$STAGING_DIR/build.prop" version_nice)
    return 0
}

detect_litegapps() {
    local module="$STAGING_DIR/module.prop"
    local archive="$STAGING_DIR/files/files.tar.xz"
    local target_root

    [ -f "$module" ] || return 1
    [ -f "$archive" ] || return 1

    if ! grep -qi 'litegapps' "$module" 2>/dev/null; then
        return 1
    fi

    PACKAGE_VERSION=$(read_prop_file_value "$module" version)
    PACKAGE_DATE=$(read_prop_file_value "$module" date)

    rm -rf "$LITE_EXTRACT_DIR"
    mkdir -p "$LITE_EXTRACT_DIR" || {
        fail_install "Unable to prepare LiteGapps extraction directory."
        return 2
    }

    set_install_stage "extracting" "LiteGapps detected; extracting files/files.tar.xz with trusted system tools."
    log "LiteGapps wrapper detected; safely extracting files/files.tar.xz"
    if ! extract_xz_tar_safely "$archive" "$LITE_EXTRACT_DIR"; then
        fail_install "LiteGapps XZ/TAR payload could not be extracted. System XZ support failed and no hash-approved LiteGapps extractor path succeeded."
        return 2
    fi

    target_root="$LITE_EXTRACT_DIR/$EXPECTED_ARCH/$EXPECTED_API/system"
    if [ ! -d "$target_root/product" ] || [ ! -d "$target_root/system_ext" ]; then
        local arches apis item
        arches=""
        apis=""
        for item in "$LITE_EXTRACT_DIR"/*; do
            [ -d "$item" ] && arches="$arches ${item##*/}"
        done
        for item in "$LITE_EXTRACT_DIR/$EXPECTED_ARCH"/*; do
            [ -d "$item" ] && apis="$apis ${item##*/}"
        done
        [ -n "$arches" ] || arches="unknown"
        [ -n "$apis" ] || apis="unknown"
        fail_install "LiteGapps does not contain $EXPECTED_ARCH / API $EXPECTED_API. Found arch: $arches API: $apis"
        return 2
    fi

    PACKAGE_FAMILY="LiteGapps"
    PACKAGE_SOURCE_ROOT="$target_root"
    PACKAGE_ARCH="$EXPECTED_ARCH"
    PACKAGE_API="$EXPECTED_API"
    return 0
}

detect_package_family() {
    PACKAGE_FAMILY="unknown"
    PACKAGE_SOURCE_ROOT=""
    PACKAGE_ARCH=""
    PACKAGE_API=""
    PACKAGE_VERSION=""
    PACKAGE_DATE=""

    set_install_stage "detecting" "Detecting supported GApps package family and Android partition layout."

    detect_litegapps
    case $? in
        0) return 0 ;;
        2) return 1 ;;
    esac

    detect_mindthegapps
    case $? in
        0) return 0 ;;
        2) return 1 ;;
    esac

    fail_install "Unsupported GApps package layout. MouklisOS could not locate a compatible Android product/system_ext payload."
    return 1
}

validate_source_payload() {
    local root="$PACKAGE_SOURCE_ROOT"

    [ -n "$root" ] && [ -d "$root/product" ] && [ -d "$root/system_ext" ] || {
        fail_install "Detected package payload is incomplete: product/system_ext trees are missing."
        return 1
    }

    if [ ! -f "$root/product/priv-app/GmsCore/GmsCore.apk" ] && \
       [ ! -f "$root/product/priv-app/PrebuiltGmsCore/PrebuiltGmsCore.apk" ]; then
        fail_install "Google Play services not found in the detected product partition."
        return 1
    fi

    [ -f "$root/product/priv-app/Phonesky/Phonesky.apk" ] || {
        fail_install "Google Play Store (Phonesky.apk) was not found in the detected product partition."
        return 1
    }

    [ -f "$root/system_ext/priv-app/GoogleServicesFramework/GoogleServicesFramework.apk" ] || {
        fail_install "Google Services Framework was not found in the detected system_ext partition."
        return 1
    }

    [ -f "$root/product/etc/sysconfig/google.xml" ] || {
        fail_install "Google sysconfig (product/etc/sysconfig/google.xml) is missing."
        return 1
    }

    if ! grep -Rqs 'com.google.android.gms' "$root/product/etc/permissions" 2>/dev/null; then
        fail_install "No product permission XML granting Google Play services privileges was found."
        return 1
    fi

    if ! grep -Rqs 'com.google.android.gsf' "$root/system_ext/etc/permissions" 2>/dev/null; then
        fail_install "No system_ext permission XML for Google Services Framework was found."
        return 1
    fi

    return 0
}

write_package_metadata() {
    : > "$INFO_FILE"

    echo "installer_version=$INSTALLER_VERSION" >> "$INFO_FILE"
    echo "package_family=$PACKAGE_FAMILY" >> "$INFO_FILE"
    echo "package_arch=${PACKAGE_ARCH:-$EXPECTED_ARCH}" >> "$INFO_FILE"
    echo "package_api=${PACKAGE_API:-$EXPECTED_API}" >> "$INFO_FILE"
    [ -n "$PACKAGE_VERSION" ] && echo "package_version=$PACKAGE_VERSION" >> "$INFO_FILE"
    [ -n "$PACKAGE_DATE" ] && echo "package_date=$PACKAGE_DATE" >> "$INFO_FILE"
    echo "source_zip=$TEMP_ZIP" >> "$INFO_FILE"
    echo "installed_epoch=$(date +%s 2>/dev/null)" >> "$INFO_FILE"

    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$TEMP_ZIP" > "$HASH_FILE" 2>/dev/null
    else
        : > "$HASH_FILE"
    fi

    chmod 0644 "$INFO_FILE" "$HASH_FILE" 2>/dev/null
}

normalize_payload_tree() {
    local tree="$1"
    local item base

    [ -d "$tree" ] || return 1

    find "$tree" -type d 2>/dev/null | while read -r item; do
        chmod 0755 "$item" 2>/dev/null || :
        chown 0:0 "$item" 2>/dev/null || :
        chcon -h u:object_r:system_file:s0 "$item" 2>/dev/null || :
    done

    find "$tree" -type f 2>/dev/null | while read -r item; do
        base=${item##*/}
        case "$base" in
            *.sh) chmod 0755 "$item" 2>/dev/null || : ;;
            *.*)  chmod 0644 "$item" 2>/dev/null || : ;;
            *)    chmod 0755 "$item" 2>/dev/null || : ;;
        esac
        chown 0:0 "$item" 2>/dev/null || :
        chcon -h u:object_r:system_file:s0 "$item" 2>/dev/null || :
    done

    # Preserve symlink objects while making their ownership/context best-effort.
    find "$tree" -type l 2>/dev/null | while read -r item; do
        chown -h 0:0 "$item" 2>/dev/null || :
        chcon -h u:object_r:system_file:s0 "$item" 2>/dev/null || :
    done

    return 0
}

validate_prepared_payload() {
    if [ ! -f "$PAYLOAD_NEW/product/priv-app/GmsCore/GmsCore.apk" ] && \
       [ ! -f "$PAYLOAD_NEW/product/priv-app/PrebuiltGmsCore/PrebuiltGmsCore.apk" ]; then
        return 1
    fi

    [ -f "$PAYLOAD_NEW/product/priv-app/Phonesky/Phonesky.apk" ] || return 1
    [ -f "$PAYLOAD_NEW/system_ext/priv-app/GoogleServicesFramework/GoogleServicesFramework.apk" ] || return 1
    [ -f "$PAYLOAD_NEW/product/etc/sysconfig/google.xml" ] || return 1
    grep -Rqs 'com.google.android.gms' "$PAYLOAD_NEW/product/etc/permissions" 2>/dev/null || return 1
    grep -Rqs 'com.google.android.gsf' "$PAYLOAD_NEW/system_ext/etc/permissions" 2>/dev/null || return 1
    return 0
}

install_gapps() {
    local current_state

    current_state=$(getprop persist.sys.mouklis.gapps_state 2>/dev/null)
    CURRENT_REQUEST_TOKEN=$(getprop sys.mouklis.gapps_request 2>/dev/null)
    [ -n "$CURRENT_REQUEST_TOKEN" ] || CURRENT_REQUEST_TOKEN="direct-$(date +%s 2>/dev/null)"
    CURRENT_OPERATION_SOURCE=$(getprop sys.mouklis.gapps_source 2>/dev/null)
    [ -n "$CURRENT_OPERATION_SOURCE" ] || CURRENT_OPERATION_SOURCE="unknown"

    # ACK is deliberately the first observable action. Settings must never infer
    # service startup merely because its setprop command returned success.
    setprop sys.mouklis.gapps_ack "$CURRENT_REQUEST_TOKEN"
    setprop sys.mouklis.gapps_stage "accepted"
    clear_error
    set_state "installing"

    prepare_our_directories || {
        set_error "Unable to prepare MouklisOS GApps directories."
        set_state "error"
        setprop sys.mouklis.gapps_stage "error"
        return 1
    }

    : > "$LOG_FILE"
    chmod 0644 "$LOG_FILE" 2>/dev/null

    operation_begin "install"
    operation_event "accepted" "Android init started the privileged installer service and acknowledged the request."
    log "INSTALLATION REQUESTED token=$CURRENT_REQUEST_TOKEN source=$CURRENT_OPERATION_SOURCE"

    if [ ! -f "$TEMP_ZIP" ]; then
        fail_install "Installer ZIP was not found at $TEMP_ZIP"
        return 1
    fi

    if [ "$current_state" = "active" ] || [ "$current_state" = "activating" ] || [ -f "$ACTIVE_MARKER" ]; then
        fail_install "Google Services are currently active. Remove them before reinstalling."
        return 1
    fi

    set_install_stage "preflight" "Checking OverlayFS availability and userdata overlay health."

    if ! ensure_overlayfs_available; then
        fail_install "OverlayFS is not available in this kernel. No system changes were prepared."
        return 1
    fi

    if ! run_overlay_self_test; then
        fail_install "OverlayFS self-test failed on userdata. No system changes were prepared."
        return 1
    fi

    cleanup_staging
    mkdir -p "$STAGING_DIR" || {
        fail_install "Unable to create extraction directory."
        return 1
    }

    set_install_stage "validating" "Validating ZIP member paths before extraction."
    if ! list_zip_members; then
        fail_install "ZIP member validation failed. The archive is corrupt or contains unsafe paths."
        return 1
    fi

    set_install_stage "extracting-wrapper" "Extracting the outer GApps ZIP wrapper."
    log "Extracting external GApps package wrapper"
    unzip -q -o "$TEMP_ZIP" -d "$STAGING_DIR"
    if [ $? -ne 0 ]; then
        fail_install "ZIP extraction failed. The package may be incomplete or corrupted."
        return 1
    fi

    detect_package_family || return 1
    validate_source_payload || return 1
    operation_event "validated-payload" "Detected $PACKAGE_FAMILY payload for architecture $PACKAGE_ARCH / API $PACKAGE_API."
    log "Detected $PACKAGE_FAMILY payload for architecture $PACKAGE_ARCH / API $PACKAGE_API"

    set_install_stage "preparing" "Normalizing the detected package into MouklisOS product/system_ext payloads."
    rm -rf "$PAYLOAD_NEW"
    mkdir -p "$PAYLOAD_NEW/product" "$PAYLOAD_NEW/system_ext" || {
        fail_install "Unable to prepare the new Google Services payload."
        return 1
    }

    log "Normalizing detected /product payload"
    cp -a "$PACKAGE_SOURCE_ROOT/product/." "$PAYLOAD_NEW/product/" || {
        fail_install "Failed to copy the detected /product payload."
        return 1
    }

    log "Normalizing detected /system_ext payload"
    cp -a "$PACKAGE_SOURCE_ROOT/system_ext/." "$PAYLOAD_NEW/system_ext/" || {
        fail_install "Failed to copy the detected /system_ext payload."
        return 1
    }

    log "Normalizing Google payload ownership, permissions and SELinux labels"
    normalize_payload_tree "$PAYLOAD_NEW/product" || {
        fail_install "Failed to normalize the /product payload."
        return 1
    }
    normalize_payload_tree "$PAYLOAD_NEW/system_ext" || {
        fail_install "Failed to normalize the /system_ext payload."
        return 1
    }

    set_install_stage "final-validation" "Validating the normalized payload before atomic commit."

    if ! validate_prepared_payload; then
        fail_install "Prepared payload failed final validation. Nothing was activated."
        return 1
    fi

    write_package_metadata

    rm -rf "$PAYLOAD_DIR"
    mv "$PAYLOAD_NEW" "$PAYLOAD_DIR" || {
        fail_install "Unable to activate the prepared payload directory."
        return 1
    }

    rm -rf "$WORK_DIR"
    mkdir -p "$WORK_DIR/product" "$WORK_DIR/system_ext"
    chmod 0755 "$BASE_DIR" "$PAYLOAD_DIR" "$PRODUCT_UPPER" "$SYSTEM_EXT_UPPER" "$WORK_DIR" 2>/dev/null

    echo "$PACKAGE_FAMILY prepared for MouklisOS by installer $INSTALLER_VERSION" > "$MARKER_FILE"
    echo "activation_pending=1" > "$ACTIVATION_PENDING"
    chmod 0644 "$MARKER_FILE" "$ACTIVATION_PENDING" 2>/dev/null

    rm -f "$BOOT_ATTEMPTED" "$ACTIVE_MARKER" "$DISABLED_MARKER" "$DEGRADED_MARKER" "$REMOVE_PENDING" "$REMOVAL_IN_PROGRESS" "$REMOVAL_BOOT_ATTEMPTED" "$REMOVAL_FAILED"
    rm -rf "$REMOVAL_BACKUP"

    rm -f "$TEMP_ZIP"
    cleanup_staging

    clear_error
    set_state "installed"
    setprop sys.mouklis.gapps_stage "installed"
    operation_event "installed" "Payload validation and atomic commit completed successfully."
    operation_finish "PREPARED" "Google Services payload is ready; rebooting for guarded Aaropa activation."
    record_planned_reboot "gapps_activation" "install" "Google Services payload prepared successfully; rebooting for guarded Aaropa activation." || :
    log "Installation prepared successfully. Rebooting for Aaropa early-boot activation."
    sync
    sleep 3
    reboot

    # reboot() normally never returns. If it does, the marker must not survive and
    # misclassify some unrelated future reboot as a Google Services transaction.
    clear_planned_reboot_marker
    set_error "Google Services were prepared, but the requested reboot did not start."
    set_state "installed"
    setprop sys.mouklis.gapps_stage "reboot-failed"
    operation_event "reboot-failed" "The payload is prepared, but Android did not enter the requested reboot."
    operation_finish "ERROR" "The payload remains prepared. Reboot manually before using Google Services."
    return 1
}

sync_state_from_markers() {
    prepare_our_directories || return 0

    if [ -f "$REMOVE_PENDING" ] || [ -f "$REMOVAL_IN_PROGRESS" ]; then
        clear_error
        set_state "removing"
        return 0
    fi

    if [ -f "$REMOVAL_FAILED" ]; then
        local reason
        reason=$(cat "$REMOVAL_FAILED" 2>/dev/null)
        set_error "${reason:-Google Services removal was rolled back after an unsuccessful boot.}"
        set_state "active"
        return 0
    fi

    if [ -f "$DISABLED_MARKER" ]; then
        local reason
        reason=$(cat "$DISABLED_MARKER" 2>/dev/null)
        set_error "${reason:-Google Services were automatically disabled after a failed boot.}"
        set_state "rolled_back"
        return 0
    fi

    if [ -f "$DEGRADED_MARKER" ]; then
        local reason
        reason=$(cat "$DEGRADED_MARKER" 2>/dev/null)
        set_error "${reason:-Google Services are mounted but runtime verification is degraded.}"
        set_state "degraded"
        return 0
    fi

    if [ -f "$ACTIVE_MARKER" ]; then
        clear_error
        set_state "active"
        return 0
    fi

    if [ -f "$ACTIVATION_PENDING" ] && [ -f "$BOOT_ATTEMPTED" ]; then
        clear_error
        set_state "activating"
        return 0
    fi

    if [ -f "$MARKER_FILE" ]; then
        clear_error
        set_state "installed"
        return 0
    fi

    clear_error
    set_state "none"
    return 0
}

google_runtime_health_reason() {
    if [ ! -f /product/priv-app/GmsCore/GmsCore.apk ] && \
       [ ! -f /product/priv-app/PrebuiltGmsCore/PrebuiltGmsCore.apk ]; then
        echo "Google Play services APK is not visible in /product after boot completion."
        return 1
    fi

    if [ ! -f /system_ext/priv-app/GoogleServicesFramework/GoogleServicesFramework.apk ]; then
        echo "Google Services Framework APK is not visible in /system_ext after boot completion."
        return 1
    fi

    if [ ! -f /product/priv-app/Phonesky/Phonesky.apk ]; then
        echo "Google Play Store APK is not visible in /product after boot completion."
        return 1
    fi

    if ! cmd package path com.google.android.gms 2>/dev/null | grep -q '^package:'; then
        echo "PackageManager has not registered com.google.android.gms."
        return 1
    fi

    if ! cmd package path com.google.android.gsf 2>/dev/null | grep -q '^package:'; then
        echo "PackageManager has not registered com.google.android.gsf."
        return 1
    fi

    if ! cmd package path com.android.vending 2>/dev/null | grep -q '^package:'; then
        echo "PackageManager has not registered com.android.vending."
        return 1
    fi

    return 0
}

mark_runtime_degraded() {
    local reason="$1"

    echo "$reason" > "$DEGRADED_MARKER"
    chmod 0644 "$DEGRADED_MARKER" 2>/dev/null
    set_error "$reason"
    set_state "degraded"
    log "DEGRADED: $reason"
}

mark_runtime_active() {
    rm -f "$DEGRADED_MARKER"
    clear_error
    set_state "active"
}

mark_boot_success() {
    local health_reason

    if [ -f "$REMOVAL_IN_PROGRESS" ]; then
        log "Android reached boot completion without the Google overlay; finalizing guarded removal"
        rm -rf "$REMOVAL_BACKUP" "$PAYLOAD_DIR" "$WORK_DIR"
        rm -f "$MARKER_FILE" "$ACTIVATION_PENDING" "$BOOT_ATTEMPTED" "$ACTIVE_MARKER" \
            "$DISABLED_MARKER" "$DEGRADED_MARKER" "$REMOVE_PENDING" "$REMOVAL_IN_PROGRESS" \
            "$REMOVAL_BOOT_ATTEMPTED" "$REMOVAL_FAILED" "$INFO_FILE" "$HASH_FILE"
        clear_error
        set_state "none"
        setprop sys.mouklis.gapps_stage "none"
        operation_event "remove-complete" "Android reached boot_completed without the Google overlay; guarded removal was committed."
        sync
        return 0
    fi

    [ -f "$MARKER_FILE" ] || {
        set_state "none"
        return 0
    }

    if [ -f "$DISABLED_MARKER" ]; then
        sync_state_from_markers
        return 0
    fi

    # Reaching sys.boot_completed is the success boundary for the guarded first
    # activation.  Never roll back an already-booted Google system package set
    # merely because /proc/mounts uses a different textual mountpoint after
    # switch_root or because a Google runtime package is temporarily unhealthy.
    if [ -f "$ACTIVATION_PENDING" ] && [ -f "$BOOT_ATTEMPTED" ]; then
        rm -f "$ACTIVATION_PENDING" "$BOOT_ATTEMPTED"
        echo "boot_verified=1" > "$ACTIVE_MARKER"
        chmod 0644 "$ACTIVE_MARKER" 2>/dev/null
        log "Android reached boot completion; guarded Google Services activation is now permanent"
        operation_event "boot-verified" "Android reached sys.boot_completed=1 with the Google Services overlay mounted."
    fi

    if [ -f "$ACTIVE_MARKER" ]; then
        health_reason=$(google_runtime_health_reason)
        if [ $? -eq 0 ]; then
            mark_runtime_active
            setprop sys.mouklis.gapps_stage "active"
            operation_event "active" "Google Services runtime verification passed after boot completion."
            log "Google Services runtime verification passed"
        else
            # Keep active.ok and the payload intact.  A degraded Google runtime
            # must never change the system package set on the next boot.
            mark_runtime_degraded "$health_reason"
        fi
        sync
        return 0
    fi

    sync_state_from_markers
    return 0
}

package_paths() {
    cmd package path "$1" 2>/dev/null | sed -n 's/^package://p'
}

package_has_data_update() {
    local package="$1"
    package_paths "$package" | grep -q '^/data/app/'
}

wait_for_system_package_path() {
    local package="$1"
    local tries=0
    local paths

    while [ "$tries" -lt 20 ]; do
        paths=$(package_paths "$package")
        if [ -z "$paths" ]; then
            # Some optional Google components may disappear completely after
            # uninstalling their update. That is safe for the removal transaction.
            return 0
        fi
        if ! echo "$paths" | grep -q '^/data/app/'; then
            return 0
        fi
        sleep 1
        tries=$((tries + 1))
    done
    return 1
}

revert_updated_system_package() {
    local package="$1"

    if ! package_has_data_update "$package"; then
        log "Removal preflight: $package has no /data/app system update"
        return 0
    fi

    log "Removal preflight: reverting updated system package $package"
    cmd package uninstall-system-updates "$package" >/dev/null 2>&1 || \
        pm uninstall-system-updates "$package" >/dev/null 2>&1 || return 1

    wait_for_system_package_path "$package"
}

prepare_safe_removal_runtime() {
    local package
    for package in com.google.android.gms com.android.vending com.google.android.gsf; do
        revert_updated_system_package "$package" || {
            set_error "Unable to safely revert the updated system copy of $package. Removal was cancelled."
            set_state "active"
            log "REMOVAL CANCELLED: updated system package $package could not be reverted"
            return 1
        }
    done
    return 0
}

request_remove_gapps() {
    CURRENT_REQUEST_TOKEN=$(getprop sys.mouklis.gapps_remove_request 2>/dev/null)
    [ -n "$CURRENT_REQUEST_TOKEN" ] || CURRENT_REQUEST_TOKEN="direct-remove-$(date +%s 2>/dev/null)"
    CURRENT_OPERATION_SOURCE="settings"

    # Same transport contract as installation: acknowledge real service startup.
    setprop sys.mouklis.gapps_remove_ack "$CURRENT_REQUEST_TOKEN"
    setprop sys.mouklis.gapps_stage "remove-accepted"
    clear_error
    set_state "removing"

    prepare_our_directories || {
        set_error "Unable to prepare MouklisOS GApps directories for removal."
        set_state "active"
        setprop sys.mouklis.gapps_stage "error"
        return 1
    }

    operation_begin "remove"
    operation_event "remove-accepted" "Android init started the guarded Google Services remover and acknowledged the request."
    log "REMOVAL REQUESTED token=$CURRENT_REQUEST_TOKEN"

    if [ ! -f "$MARKER_FILE" ] && [ ! -f "$ACTIVE_MARKER" ]; then
        set_state "none"
        setprop sys.mouklis.gapps_stage "none"
        operation_event "nothing-to-remove" "No installed or active Google Services payload was found."
        operation_finish "NO_ACTION" "Google Services are not installed."
        return 0
    fi

    operation_event "remove-preflight" "Reverting updated system-package copies before disabling the system overlay."

    # While the Google overlay is still mounted, ask PackageManager to revert
    # /data/app updates of the core updated-system-apps back to their system
    # originals. Removing the system overlay underneath updated copies was the
    # unsafe V4.2 behavior that could leave PackageManager in an inconsistent
    # state on the next boot.
    prepare_safe_removal_runtime || {
        operation_event "error" "PackageManager preflight could not safely revert one or more updated Google system packages."
        operation_finish "ERROR" "$(getprop sys.mouklis.gapps_error 2>/dev/null)"
        return 1
    }

    # Aaropa performs a guarded removal transaction on the next boot. The payload
    # is moved to a rollback backup, not deleted. If Android cannot reach
    # boot_completed, the following boot restores the payload automatically.
    echo "remove_on_next_boot=1" > "$REMOVE_PENDING"
    chmod 0644 "$REMOVE_PENDING" 2>/dev/null
    rm -f "$REMOVAL_FAILED"
    setprop sys.mouklis.gapps_stage "remove-staged"
    operation_event "remove-staged" "Removal transaction staged. Aaropa will boot once without the payload while retaining a rollback backup."
    operation_finish "REMOVAL_STAGED" "Rebooting into guarded removal verification."
    record_planned_reboot "gapps_removal" "remove" "Google Services removal transaction staged; rebooting into guarded removal verification." || :
    sync
    sleep 2
    reboot

    clear_planned_reboot_marker
    set_error "Google Services removal was staged, but the requested reboot did not start."
    set_state "active"
    setprop sys.mouklis.gapps_stage "remove-reboot-failed"
    operation_event "remove-reboot-failed" "Removal is staged, but Android did not enter the requested reboot."
    operation_finish "ERROR" "Removal has not been applied yet. Reboot manually or cancel the pending removal before further changes."
    return 1
}

case "$1" in
    install)
        setenforce 0 >/dev/null 2>&1
        install_gapps
        exit $?
        ;;
    status-sync|mount|"")
        sync_state_from_markers
        exit $?
        ;;
    boot-success)
        mark_boot_success
        exit $?
        ;;
    remove)
        setenforce 0 >/dev/null 2>&1
        request_remove_gapps
        exit $?
        ;;
    *)
        log "ERROR: Unknown command: $1"
        exit 2
        ;;
esac
