#!/system/bin/sh
# MouklisOS Diagnostics - lifecycle report / Android finalizer
# Version 3.1 - direct DropBox watchdog stacks + framework restart detection
#
# The Aaropa initrd archives the previous kernel session before Android starts.
# This helper keeps a lightweight runtime incident journal, records clean and
# planned shutdown/reboot requests, captures deep watchdog evidence, and combines
# the previous session with the current Aaropa + Android boot into one report
# consumed by Mouklis Diagnostics.

BASE_DIR="/data/local/mouklis/diagnostics"
EARLY_REPORT="$BASE_DIR/early_boot.log"
INTERNAL_REPORT="$BASE_DIR/latest_boot.txt"
TMP_REPORT="$BASE_DIR/latest_boot.txt.new"
CURRENT_BOOT_ID="$BASE_DIR/current_boot_id"
CURRENT_SESSION="$BASE_DIR/current_session.info"
CURRENT_RUNTIME="$BASE_DIR/runtime_current.log"
CURRENT_SHUTDOWN="$BASE_DIR/shutdown_current.info"
CURRENT_PLANNED_REBOOT="$BASE_DIR/planned_reboot_current.info"
CURRENT_WATCHDOG="$BASE_DIR/watchdog_current.txt"
PREVIOUS_DIR="$BASE_DIR/previous_session"
EXPORT_DIR="/data/media/0/MouklisDiagnostics/Boot"
EXPORT_REPORT="$EXPORT_DIR/latest_boot.txt"
EXPORT_TMP="$EXPORT_DIR/latest_boot.txt.new"
WATCHDOG_EXPORT="$EXPORT_DIR/latest_watchdog_capture.txt"
WATCHDOG_EXPORT_TMP="$EXPORT_DIR/latest_watchdog_capture.txt.new"
RUNTIME_MAX_BYTES=1048576
WATCHDOG_MAX_BYTES=4194304
GAPPS_OPERATION="/data/local/mouklis/gapps/last_operation.txt"

klog() {
    echo "MOUKLIS_BOOT_FINALIZER: $1" >/dev/kmsg 2>/dev/null || :
}

current_boot_id() {
    cat /proc/sys/kernel/random/boot_id 2>/dev/null
}

current_uptime() {
    awk '{print $1}' /proc/uptime 2>/dev/null | head -n 1
}

current_runtime_count() {
    local pattern="$1"
    local count

    [ -f "$CURRENT_RUNTIME" ] || {
        echo 0
        return
    }

    count=$(grep -Ec "$pattern" "$CURRENT_RUNTIME" 2>/dev/null || true)
    echo "${count:-0}"
}

append_property() {
    local name="$1"
    local value
    value=$(getprop "$name" 2>/dev/null)
    printf '%s=%s\n' "$name" "$value" >>"$TMP_REPORT"
}

append_marker() {
    local path="$1"
    if [ -e "$path" ]; then
        printf '%s : PRESENT\n' "$path" >>"$TMP_REPORT"
    else
        printf '%s : MISSING\n' "$path" >>"$TMP_REPORT"
    fi
}

append_previous_value() {
    local file="$1"
    local key="$2"
    local label="$3"
    local value
    value=$(grep -m1 "^${key}=" "$file" 2>/dev/null | cut -d= -f2-)
    [ -n "$value" ] && printf '%s: %s\n' "$label" "$value" >>"$TMP_REPORT"
}

previous_runtime_watchdog_count() {
    local count
    [ -f "$PREVIOUS_DIR/runtime.log" ] || {
        echo 0
        return
    }
    count=$(grep -Eic 'WATCHDOG KILLING SYSTEM PROCESS|system_server.*watchdog|comm="watchdog"|Service .zygote. onrestart|zygote.*restart|FRAMEWORK_RESTART_DETECTED|binder: send failed reply' \
        "$PREVIOUS_DIR/runtime.log" 2>/dev/null || true)
    echo "${count:-0}"
}

previous_runtime_native_crash_count() {
    local count
    [ -f "$PREVIOUS_DIR/runtime.log" ] || {
        echo 0
        return
    }
    # Generic crash_dump/tombstoned backtrace collection is excluded here.
    # system_server Watchdog intentionally requests many debuggerd backtraces;
    # counting them as crashes produced large false-positive totals in V2.
    count=$(grep -Eic 'Fatal signal [0-9]+|native crash|FATAL EXCEPTION:|ANR in |tombstone written to|Tombstone written to' \
        "$PREVIOUS_DIR/runtime.log" 2>/dev/null || true)
    echo "${count:-0}"
}

previous_runtime_has_orderly_shutdown() {
    [ -f "$PREVIOUS_DIR/runtime.log" ] || return 1
    grep -Eq 'ShutdownThread: Sending shutdown broadcast|ShutdownThread: Shutting down activity manager|ShutdownThread: Shutting down package manager' \
        "$PREVIOUS_DIR/runtime.log" 2>/dev/null
}

pstore_has_crash_evidence() {
    local file
    [ -d /sys/fs/pstore ] || return 1
    for file in /sys/fs/pstore/*; do
        [ -f "$file" ] || continue
        if grep -Eiq 'Kernel panic|panic|Oops:|BUG:|watchdog.*lockup|soft lockup|hard LOCKUP' "$file" 2>/dev/null; then
            return 0
        fi
    done
    return 1
}

append_previous_session() {
    local shutdown_reason watchdog_count native_count classification previous_completed previous_uptime

    {
        echo "===== PREVIOUS SYSTEM SESSION / LAST SHUTDOWN ====="
    } >>"$TMP_REPORT"

    if [ ! -d "$PREVIOUS_DIR" ]; then
        echo "Previous session: unavailable (no archived earlier kernel session yet)" >>"$TMP_REPORT"
        echo >>"$TMP_REPORT"
        return
    fi

    if [ -f "$PREVIOUS_DIR/archive.info" ]; then
        append_previous_value "$PREVIOUS_DIR/archive.info" boot_id "Previous boot ID"
    fi
    if [ -f "$PREVIOUS_DIR/session.info" ]; then
        append_previous_value "$PREVIOUS_DIR/session.info" started "Previous session started"
        append_previous_value "$PREVIOUS_DIR/session.info" kernel "Previous kernel"
    fi

    previous_completed=$(grep -m1 '^Android boot completed:' "$PREVIOUS_DIR/boot_report.txt" 2>/dev/null | cut -d: -f2- | xargs)
    previous_uptime=$(grep -m1 '^Uptime:' "$PREVIOUS_DIR/boot_report.txt" 2>/dev/null | cut -d: -f2- | xargs)
    [ -n "$previous_completed" ] && echo "Previous Android boot completed: $previous_completed" >>"$TMP_REPORT"
    [ -n "$previous_uptime" ] && echo "Previous report uptime snapshot: $previous_uptime" >>"$TMP_REPORT"

    watchdog_count=$(previous_runtime_watchdog_count)
    native_count=$(previous_runtime_native_crash_count)
    echo "Previous watchdog/framework indicators: $watchdog_count" >>"$TMP_REPORT"
    echo "Previous native/fatal crash indicators: $native_count" >>"$TMP_REPORT"

    if [ -f "$PREVIOUS_DIR/planned_reboot.info" ]; then
        local planned_reason
        planned_reason=$(grep -m1 '^reason=' "$PREVIOUS_DIR/planned_reboot.info" 2>/dev/null | cut -d= -f2-)
        case "$planned_reason" in
            gapps_activation) classification="PLANNED REBOOT - GOOGLE SERVICES ACTIVATION" ;;
            gapps_removal) classification="PLANNED REBOOT - GOOGLE SERVICES REMOVAL" ;;
            *) classification="PLANNED REBOOT" ;;
        esac
        echo "Previous session end classification: $classification" >>"$TMP_REPORT"
        echo "--- Planned reboot marker ---" >>"$TMP_REPORT"
        cat "$PREVIOUS_DIR/planned_reboot.info" >>"$TMP_REPORT" 2>/dev/null
        if [ -f "$PREVIOUS_DIR/shutdown.info" ]; then
            echo "--- Android power request evidence ---" >>"$TMP_REPORT"
            cat "$PREVIOUS_DIR/shutdown.info" >>"$TMP_REPORT" 2>/dev/null
        fi
    elif [ -f "$PREVIOUS_DIR/shutdown.info" ]; then
        shutdown_reason=$(grep -m1 '^reason=' "$PREVIOUS_DIR/shutdown.info" 2>/dev/null | cut -d= -f2-)
        case "$shutdown_reason" in
            reboot*) classification="CLEAN REBOOT REQUEST" ;;
            shutdown*|poweroff*) classification="CLEAN SHUTDOWN REQUEST" ;;
            orderly_android_shutdown_observed*) classification="ORDERLY ANDROID SHUTDOWN OBSERVED" ;;
            *) classification="ORDERLY ANDROID POWER REQUEST" ;;
        esac
        echo "Previous session end classification: $classification" >>"$TMP_REPORT"
        cat "$PREVIOUS_DIR/shutdown.info" >>"$TMP_REPORT" 2>/dev/null
    elif pstore_has_crash_evidence; then
        echo "Previous session end classification: KERNEL CRASH/PANIC EVIDENCE FOUND" >>"$TMP_REPORT"
        echo "No clean Android shutdown marker was written before the kernel session ended." >>"$TMP_REPORT"
    elif previous_runtime_has_orderly_shutdown; then
        echo "Previous session end classification: ORDERLY ANDROID SHUTDOWN OBSERVED (power-request marker missing)" >>"$TMP_REPORT"
        echo "ShutdownThread completed the Android shutdown sequence, but the sys.powerctl marker was not persisted; exact reboot/poweroff reason is unavailable." >>"$TMP_REPORT"
    else
        echo "Previous session end classification: UNGRACEFUL/EXTERNAL RESET OR POWER LOSS (exact cause not proven)" >>"$TMP_REPORT"
        echo "No orderly Android shutdown evidence, clean power marker, or pstore crash record was found before the kernel boot ID changed." >>"$TMP_REPORT"
    fi

    if [ -f "$PREVIOUS_DIR/runtime.log" ]; then
        {
            echo
            echo "--- Previous session important runtime events (tail) ---"
            tail -n 180 "$PREVIOUS_DIR/runtime.log" 2>/dev/null
        } >>"$TMP_REPORT"
    else
        echo "Previous runtime event journal: unavailable" >>"$TMP_REPORT"
    fi

    if [ -f "$PREVIOUS_DIR/watchdog.txt" ]; then
        {
            echo
            echo "--- Previous session deep watchdog capture (tail) ---"
            tail -n 1200 "$PREVIOUS_DIR/watchdog.txt" 2>/dev/null
        } >>"$TMP_REPORT"
    fi

    echo >>"$TMP_REPORT"
}

append_pstore() {
    local file found=0
    {
        echo
        echo "===== PSTORE / PREVIOUS KERNEL CRASH EVIDENCE ====="
    } >>"$TMP_REPORT"

    if [ ! -d /sys/fs/pstore ]; then
        echo "pstore is not available" >>"$TMP_REPORT"
        return
    fi

    for file in /sys/fs/pstore/*; do
        [ -f "$file" ] || continue
        found=1
        echo "--- $file ---" >>"$TMP_REPORT"
        tail -n 160 "$file" >>"$TMP_REPORT" 2>/dev/null || :
    done

    [ "$found" = "1" ] || echo "No pstore records present" >>"$TMP_REPORT"
}

finalize_report() {
    local boot_id
    boot_id=$(current_boot_id)

    mkdir -p "$BASE_DIR" >/dev/null 2>&1 || return 1
    chmod 0755 /data/local/mouklis "$BASE_DIR" >/dev/null 2>&1 || :

    rm -f "$TMP_REPORT"
    : >"$TMP_REPORT" || return 1

    {
        echo "MouklisOS Lifecycle & Boot Report"
        echo "Report format: 3"
        echo "Created epoch: $(date +%s 2>/dev/null)"
        echo "Created: $(date '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null)"
        echo "Current boot ID: $boot_id"
        echo "Android boot completed: $(getprop sys.boot_completed 2>/dev/null)"
        echo "Uptime: $(cat /proc/uptime 2>/dev/null)"
        echo
    } >>"$TMP_REPORT"

    append_previous_session

    {
        echo "===== CURRENT BOOT / AAROPA EARLY BOOT ====="
    } >>"$TMP_REPORT"

    if [ -f "$EARLY_REPORT" ]; then
        cat "$EARLY_REPORT" >>"$TMP_REPORT" 2>/dev/null
    else
        echo "<Aaropa early report was not available>" >>"$TMP_REPORT"
    fi

    {
        echo
        echo "===== CURRENT ANDROID BOOT PROPERTIES ====="
    } >>"$TMP_REPORT"

    for prop in \
        ro.build.fingerprint \
        ro.build.version.release \
        ro.build.version.sdk \
        ro.product.model \
        ro.product.device \
        ro.hardware \
        ro.hardware.egl \
        ro.hardware.gralloc \
        ro.hardware.hwcomposer \
        ro.boot.bootreason \
        sys.boot.reason \
        persist.sys.boot.reason \
        sys.boot_completed \
        persist.sys.mouklis.gapps_state \
        sys.mouklis.gapps_status \
        sys.mouklis.gapps_stage \
        sys.mouklis.gapps_error \
        sys.mouklis.gapps_request \
        sys.mouklis.gapps_ack \
        sys.mouklis.gapps_remove_request \
        sys.mouklis.gapps_remove_ack \
        persist.sys.nativebridge \
        ro.dalvik.vm.native.bridge \
        ro.enable.native.bridge.exec \
        ro.enable.native.bridge.exec64
    do
        append_property "$prop"
    done

    {
        echo "SELinux getenforce=$(getenforce 2>/dev/null)"
        echo
        echo "===== MOUKLIS WINDOW BOOT ENVIRONMENT ====="

        kernel_cmdline=$(cat /proc/cmdline 2>/dev/null)
        if [ -n "$kernel_cmdline" ]; then
            echo "Kernel cmdline: $kernel_cmdline"
            pc_mode_raw=$(printf '%s\n' "$kernel_cmdline" \
                | tr ' ' '\n' \
                | sed -n 's/^PC_MODE=//p' \
                | head -n 1)
        else
            echo "Kernel cmdline: Unavailable"
            pc_mode_raw=""
        fi

        if [ -n "$pc_mode_raw" ]; then
            echo "PC_MODE raw: $pc_mode_raw"
        else
            echo "PC_MODE raw: Unavailable"
        fi

        if awk '$2 == "/system/etc/permissions/pc.xml" { found = 1 } END { exit !found }' /proc/mounts 2>/dev/null; then
            echo "pc.xml mount state: MOUNTED"
        else
            echo "pc.xml mount state: NOT_MOUNTED"
        fi

        echo
        echo "===== IMPORTANT MOUNTS ====="
        mount 2>/dev/null | grep -E ' on /(data|system|product|system_ext|vendor)( |/)| type overlay ' || true
        echo
        echo "===== GOOGLE SERVICES STATE ====="
    } >>"$TMP_REPORT"

    append_marker /product/priv-app/GmsCore/GmsCore.apk
    append_marker /product/priv-app/PrebuiltGmsCore/PrebuiltGmsCore.apk
    append_marker /product/priv-app/Phonesky/Phonesky.apk
    append_marker /system_ext/priv-app/GoogleServicesFramework/GoogleServicesFramework.apk
    append_marker /data/local/mouklis/gapps/installed.ok
    append_marker /data/local/mouklis/gapps/active.ok
    append_marker /data/local/mouklis/gapps/degraded.status
    append_marker /data/local/mouklis/gapps/disabled_after_failed_boot
    append_marker /data/local/mouklis/gapps/removal.in_progress
    append_marker /data/local/mouklis/gapps/removal_failed.status

    {
        echo
        echo "PackageManager paths:"
        pm path com.google.android.gms 2>&1 || true
        pm path com.google.android.gsf 2>&1 || true
        pm path com.android.vending 2>&1 || true
        echo
        echo "===== CURRENT FRAMEWORK HEALTH SUMMARY ====="
        echo "system_server pre-watchdog indicators: $(current_runtime_count 'system_server_pre_watchdog')"
        echo "system_server watchdog kills: $(current_runtime_count 'WATCHDOG KILLING SYSTEM PROCESS')"
        echo "zygote/framework restart indicators: $(current_runtime_count "Service .zygote. onrestart|zygote.*restart|FRAMEWORK_RESTART_DETECTED")"
        echo "FATAL EXCEPTION indicators: $(current_runtime_count 'FATAL EXCEPTION:')"
        echo "ANR indicators: $(current_runtime_count 'ANR in ')"
        echo "Current kernel boot ID: $(current_boot_id)"
        echo
        echo "===== CURRENT RUNTIME INCIDENT JOURNAL ====="
        if [ -f "$CURRENT_RUNTIME" ]; then
            tail -n 320 "$CURRENT_RUNTIME" 2>/dev/null
        else
            echo "<runtime watcher has not recorded an incident>"
        fi
        echo
        echo "===== CURRENT WATCHDOG DEEP CAPTURE ====="
        if [ -f "$CURRENT_WATCHDOG" ]; then
            tail -n 1400 "$CURRENT_WATCHDOG" 2>/dev/null
        else
            echo "<no deep system_server watchdog capture recorded in this kernel session>"
        fi
        echo
        echo "===== MOUKLIS BOOT LOG LINES ====="
        logcat -b main -b system -b crash -b events -d -v threadtime 2>/dev/null \
            | grep -Ei 'MOUKLIS_BOOT|MOUKLIS_GAPPS|mouklis_gapps|mouklis_boot' \
            | tail -n 220 || true
        echo
        echo "===== ANDROID WATCHDOG / FRAMEWORK / CRASH EVIDENCE ====="
        logcat -b main -b system -b crash -b events -d -v threadtime 2>/dev/null \
            | grep -Ei 'WATCHDOG KILLING SYSTEM PROCESS|system_server_pre_watchdog|system_server_watchdog|Watchdog.*system_server|system_server.*Watchdog|comm=.?watchdog|zygote.*restart|Service .zygote. onrestart|binder: send failed reply|FATAL EXCEPTION:|Fatal signal [0-9]+|ANR in |tombstone written to' \
            | tail -n 320 || true
        echo
        echo "===== ANDROID WARNINGS / ERRORS ====="
        logcat -b main -b system -b crash -d -v threadtime '*:W' 2>/dev/null \
            | tail -n 320 || true
        echo
        echo "===== KERNEL / FILESYSTEM / GRAPHICS WARNINGS ====="
        dmesg 2>/dev/null \
            | grep -Ei 'error|fail|avc:|denied|overlay|ext4|f2fs|drm|gpu|hang|watchdog|panic|oops|lockup' \
            | tail -n 300 || true
    } >>"$TMP_REPORT"

    {
        echo
        echo "===== LATEST GOOGLE SERVICES OPERATION ====="
        if [ -f "$GAPPS_OPERATION" ]; then
            cat "$GAPPS_OPERATION" 2>/dev/null
        else
            echo "<no Google Services operation report is available>"
        fi
    } >>"$TMP_REPORT"

    append_pstore

    {
        echo
        echo "===== END OF LIFECYCLE & CURRENT BOOT REPORT ====="
    } >>"$TMP_REPORT"

    mv -f "$TMP_REPORT" "$INTERNAL_REPORT" || return 1
    chmod 0644 "$INTERNAL_REPORT" >/dev/null 2>&1 || :

    mkdir -p "$EXPORT_DIR" >/dev/null 2>&1 || {
        klog "Unable to create $EXPORT_DIR; internal report remains available"
        return 0
    }
    rm -f "$EXPORT_TMP"
    cp "$INTERNAL_REPORT" "$EXPORT_TMP" >/dev/null 2>&1 || {
        klog "Unable to copy current report to emulated storage"
        return 0
    }
    chown 1023:1023 "$EXPORT_TMP" >/dev/null 2>&1 || :
    chmod 0664 "$EXPORT_TMP" >/dev/null 2>&1 || :
    mv -f "$EXPORT_TMP" "$EXPORT_REPORT" >/dev/null 2>&1 || return 0
    chown 1023:1023 "$EXPORT_REPORT" >/dev/null 2>&1 || :
    chmod 0664 "$EXPORT_REPORT" >/dev/null 2>&1 || :
    restorecon -F "$EXPORT_REPORT" >/dev/null 2>&1 || :

    klog "Lifecycle/current boot report finalized at $EXPORT_REPORT"
    return 0
}


publish_watchdog_capture() {
    [ -f "$CURRENT_WATCHDOG" ] || return 0

    mkdir -p "$EXPORT_DIR" >/dev/null 2>&1 || return 0
    rm -f "$WATCHDOG_EXPORT_TMP"
    cp "$CURRENT_WATCHDOG" "$WATCHDOG_EXPORT_TMP" >/dev/null 2>&1 || return 0
    chown 1023:1023 "$WATCHDOG_EXPORT_TMP" >/dev/null 2>&1 || :
    chmod 0664 "$WATCHDOG_EXPORT_TMP" >/dev/null 2>&1 || :
    mv -f "$WATCHDOG_EXPORT_TMP" "$WATCHDOG_EXPORT" >/dev/null 2>&1 || return 0
    chown 1023:1023 "$WATCHDOG_EXPORT" >/dev/null 2>&1 || :
    chmod 0664 "$WATCHDOG_EXPORT" >/dev/null 2>&1 || :
    restorecon -F "$WATCHDOG_EXPORT" >/dev/null 2>&1 || :
    return 0
}

run_timeout() {
    local seconds="$1"
    shift

    if command -v timeout >/dev/null 2>&1; then
        timeout "$seconds" "$@"
        return $?
    fi

    # Avoid an unbounded Binder/dumpsys call when the framework is unhealthy.
    return 124
}

append_recent_anr_files() {
    local name file

    [ -d /data/anr ] || {
        echo "<no /data/anr directory>"
        return
    }

    ls -1t /data/anr 2>/dev/null | head -n 3 | while IFS= read -r name; do
        [ -n "$name" ] || continue
        file="/data/anr/$name"
        [ -f "$file" ] || continue
        echo "--- $file ---"
        tail -n 420 "$file" 2>/dev/null || :
        echo
    done
}

append_package_snapshot() {
    local package="$1"
    echo "--- package $package ---"

    if command -v timeout >/dev/null 2>&1; then
        run_timeout 7 dumpsys package "$package" 2>&1 \
            | grep -E 'Package \[|codePath=|resourcePath=|versionCode=|versionName=|pkgFlags=|privateFlags=|firstInstallTime=|lastUpdateTime=' \
            | head -n 80 || :
        run_timeout 5 pm path "$package" 2>&1 | head -n 40 || :
    else
        echo "<package Binder snapshot skipped: timeout command unavailable>"
    fi
}

system_server_pid() {
    local pid
    pid=$(pidof system_server 2>/dev/null | awk '{print $1}')
    if [ -z "$pid" ]; then
        pid=$(ps -A 2>/dev/null | awk '$NF=="system_server" {print $2; exit}')
    fi
    echo "$pid"
}

latest_dropbox_file_for_tag() {
    local tag="$1"
    local file base stamp_ms stamp_s now_s age_s

    [ -d /data/system/dropbox ] || return 1
    file=$(ls -1t /data/system/dropbox/"${tag}"@*.txt* 2>/dev/null | head -n 1)
    [ -n "$file" ] && [ -f "$file" ] || return 1

    # DropBox names are tag@epochMilliseconds.txt[.gz].  Reject stale files so a
    # second Watchdog in the same kernel session can never reuse an older stack.
    base=${file##*/}
    stamp_ms=${base#*@}
    stamp_ms=${stamp_ms%%.*}
    case "$stamp_ms" in
        ''|*[!0-9]*) ;;
        *)
            stamp_s=$((stamp_ms / 1000))
            now_s=$(date +%s 2>/dev/null)
            if [ -n "$now_s" ] && [ "$now_s" -ge "$stamp_s" ] 2>/dev/null; then
                age_s=$((now_s - stamp_s))
                [ "$age_s" -le 120 ] || return 1
            fi
            ;;
    esac

    echo "$file"
}

append_dropbox_file_direct() {
    local tag="$1"
    local wait_seconds="${2:-0}"
    local elapsed=0 file=""

    echo "--- Direct DropBox tag: $tag ---"

    while [ "$elapsed" -le "$wait_seconds" ]; do
        file=$(latest_dropbox_file_for_tag "$tag" 2>/dev/null)
        [ -n "$file" ] && break
        [ "$elapsed" -ge "$wait_seconds" ] && break
        sleep 1
        elapsed=$((elapsed + 1))
    done

    if [ -z "$file" ]; then
        echo "<no direct DropBox file found for $tag after ${wait_seconds}s>"
        return 1
    fi

    echo "source_file=$file"
    echo "source_size_bytes=$(wc -c <"$file" 2>/dev/null)"
    echo "----- BEGIN DIRECT DROPBOX CONTENT -----"

    case "$file" in
        *.gz)
            if command -v gzip >/dev/null 2>&1; then
                gzip -dc "$file" 2>/dev/null || :
            elif command -v zcat >/dev/null 2>&1; then
                zcat "$file" 2>/dev/null || :
            elif command -v toybox >/dev/null 2>&1 && toybox gzip -dc "$file" 2>/dev/null; then
                :
            elif command -v toybox >/dev/null 2>&1 && toybox zcat "$file" 2>/dev/null; then
                :
            elif command -v busybox >/dev/null 2>&1; then
                busybox gzip -dc "$file" 2>/dev/null || :
            else
                echo "<gzip decompressor unavailable; compressed file cannot be decoded directly>"
            fi
            ;;
        *)
            cat "$file" 2>/dev/null || :
            ;;
    esac

    echo
    echo "----- END DIRECT DROPBOX CONTENT -----"
    return 0
}

append_dropbox_tag() {
    local tag="$1"
    echo "--- Binder DropBox tag: $tag ---"

    if command -v timeout >/dev/null 2>&1; then
        run_timeout 12 dumpsys dropbox --print "$tag" 2>&1 | tail -n 900 || :
    else
        echo "<Binder DropBox dump skipped: timeout command unavailable>"
    fi
}

append_watchdog_snapshot_locked() {
    local tmp="$1"
    local tries=0 size locked=0

    while [ "$tries" -lt 8 ]; do
        if mkdir "$BASE_DIR/.watchdog_append.lock" >/dev/null 2>&1; then
            locked=1
            break
        fi
        tries=$((tries + 1))
        sleep 1
    done

    cat "$tmp" >>"$CURRENT_WATCHDOG" 2>/dev/null || :
    [ "$locked" = "1" ] && rm -rf "$BASE_DIR/.watchdog_append.lock" >/dev/null 2>&1 || :
    rm -f "$tmp" >/dev/null 2>&1 || :

    size=$(wc -c <"$CURRENT_WATCHDOG" 2>/dev/null)
    if [ -n "$size" ] && [ "$size" -gt "$WATCHDOG_MAX_BYTES" ]; then
        tail -c "$WATCHDOG_MAX_BYTES" "$CURRENT_WATCHDOG" >"$CURRENT_WATCHDOG.new" 2>/dev/null && \
            mv -f "$CURRENT_WATCHDOG.new" "$CURRENT_WATCHDOG" 2>/dev/null || :
    fi

    chmod 0644 "$CURRENT_WATCHDOG" >/dev/null 2>&1 || :
    publish_watchdog_capture
}

capture_watchdog_snapshot() {
    local kind="$1"
    local source_line="$2"
    local delay="${3:-0}"
    local tmp boot_id up now

    [ "$delay" -gt 0 ] 2>/dev/null && sleep "$delay"

    mkdir -p "$BASE_DIR" >/dev/null 2>&1 || return 1
    boot_id=$(current_boot_id)
    up=$(current_uptime)
    now=$(date '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null)
    tmp="$BASE_DIR/.watchdog_${kind}_$$_$(date +%s 2>/dev/null).tmp"

    {
        echo
        echo "################################################################"
        echo "MouklisOS Deep Watchdog Capture"
        echo "capture_type=$kind"
        echo "captured=${now:-unknown-time}"
        echo "boot_id=${boot_id:-unknown}"
        echo "uptime_seconds=${up:-unknown}"
        echo "trigger=$source_line"
        echo "boot_completed=$(getprop sys.boot_completed 2>/dev/null)"
        echo "gapps_state=$(getprop persist.sys.mouklis.gapps_state 2>/dev/null)"
        echo "gapps_status=$(getprop sys.mouklis.gapps_status 2>/dev/null)"
        echo "gapps_stage=$(getprop sys.mouklis.gapps_stage 2>/dev/null)"
        echo "gapps_error=$(getprop sys.mouklis.gapps_error 2>/dev/null)"
        echo "selinux=$(getenforce 2>/dev/null)"
        echo "system_server_pid=$(system_server_pid)"
        echo

        echo "===== PROCESS SNAPSHOT ====="
        ps -A -T 2>/dev/null | head -n 500 || ps -A 2>/dev/null | head -n 300 || :
        echo

        echo "===== GOOGLE PACKAGE SNAPSHOT ====="
        if [ "$kind" = "pre_watchdog" ]; then
            echo "<Binder package queries deferred until post-watchdog capture to avoid adding load to a blocked system_server>"
        else
            append_package_snapshot com.google.android.gms
            append_package_snapshot com.android.vending
            append_package_snapshot com.google.android.gsf
        fi
        echo

        echo "===== RECENT LOGCAT CONTEXT ====="
        logcat -b main -b system -b crash -b events -d -v threadtime 2>/dev/null | tail -n 1100 || :
        echo

        echo "===== RECENT KERNEL CONTEXT ====="
        dmesg 2>/dev/null | tail -n 500 || :
        echo

        echo "===== RECENT /data/anr STACK TRACES ====="
        append_recent_anr_files
        echo

        echo "===== DROPBOX FILE INDEX ====="
        if [ -d /data/system/dropbox ]; then
            ls -lt /data/system/dropbox 2>/dev/null | head -n 80 || :
        else
            echo "<no /data/system/dropbox directory>"
        fi
        echo

        echo "===== DROPBOX CONTENT ====="
        # Read the underlying DropBox file directly so we do not depend on Binder
        # while system_server itself is stalled.  The pre-watchdog file is usually
        # written within a few seconds after the DropBoxManager log line.
        if [ "$kind" = "pre_watchdog" ]; then
            append_dropbox_file_direct system_server_pre_watchdog 8
        else
            append_dropbox_file_direct system_server_pre_watchdog 2
            echo
            append_dropbox_file_direct system_server_watchdog 2
            echo
            # Binder dump is supplemental only after the framework is responsive.
            append_dropbox_tag system_server_pre_watchdog
            echo
            append_dropbox_tag system_server_watchdog
        fi
        echo "################################################################"
        echo
    } >"$tmp" 2>/dev/null

    append_watchdog_snapshot_locked "$tmp"
    return 0
}

schedule_watchdog_capture() {
    local kind="$1"
    local line="$2"
    local delay="$3"

    (
        capture_watchdog_snapshot "$kind" "$line" "$delay"
    ) >/dev/null 2>&1 &
}

monitor_framework_restart() {
    local initial_pid="$1"
    local source_line="$2"
    local elapsed=0 current_pid="" saw_missing=0 up
    local lock="$BASE_DIR/.framework_restart_monitor.lock"

    [ -n "$initial_pid" ] || initial_pid=$(system_server_pid)

    mkdir "$lock" >/dev/null 2>&1 || return 0

    while [ "$elapsed" -lt 60 ]; do
        current_pid=$(system_server_pid)

        if [ -z "$current_pid" ]; then
            saw_missing=1
        elif [ -n "$initial_pid" ] && [ "$current_pid" != "$initial_pid" ]; then
            up=$(current_uptime)
            printf '[uptime %ss] FRAMEWORK_RESTART_DETECTED old_system_server_pid=%s new_system_server_pid=%s source=%s\n' \
                "${up:-?}" "$initial_pid" "$current_pid" "$source_line" >>"$CURRENT_RUNTIME" 2>/dev/null || :
            sleep 3
            capture_watchdog_snapshot "framework_restart" \
                "system_server PID changed from $initial_pid to $current_pid after pre-watchdog; source=$source_line" 0
            rm -rf "$lock" >/dev/null 2>&1 || :
            return 0
        elif [ "$saw_missing" = "1" ] && [ -n "$current_pid" ]; then
            up=$(current_uptime)
            printf '[uptime %ss] FRAMEWORK_RESTART_DETECTED old_system_server_pid=%s new_system_server_pid=%s source=%s\n' \
                "${up:-?}" "${initial_pid:-unknown}" "$current_pid" "$source_line" >>"$CURRENT_RUNTIME" 2>/dev/null || :
            sleep 3
            capture_watchdog_snapshot "framework_restart" \
                "system_server disappeared and returned as PID $current_pid after pre-watchdog; source=$source_line" 0
            rm -rf "$lock" >/dev/null 2>&1 || :
            return 0
        fi

        sleep 1
        elapsed=$((elapsed + 1))
    done

    # Even if the PID did not change, take a delayed evidence pass.  This captures
    # the direct pre-watchdog DropBox file after all writers have flushed it.
    capture_watchdog_snapshot "pre_watchdog_followup" \
        "No system_server PID change observed within 60s; source=$source_line" 0
    rm -rf "$lock" >/dev/null 2>&1 || :
    return 0
}

schedule_framework_restart_monitor() {
    local initial_pid="$1"
    local line="$2"

    (
        monitor_framework_restart "$initial_pid" "$line"
    ) >/dev/null 2>&1 &
}

record_observed_shutdown() {
    local source_line="$1"
    local reason boot_id up

    mkdir -p "$BASE_DIR" >/dev/null 2>&1 || return 1
    boot_id=$(current_boot_id)
    up=$(current_uptime)
    reason=$(getprop sys.powerctl 2>/dev/null)
    [ -n "$reason" ] || reason="orderly_android_shutdown_observed"

    # The long-running watcher is already alive when Android starts shutting down,
    # so it is a more reliable fallback than spawning a new init service late in
    # teardown.  Keep the first marker unless a later sys.powerctl value provides
    # a more precise reboot/poweroff reason.
    if [ ! -f "$CURRENT_SHUTDOWN" ] || [ "$reason" != "orderly_android_shutdown_observed" ]; then
        {
            echo "reason=$reason"
            echo "requested_epoch=$(date +%s 2>/dev/null)"
            echo "requested=$(date '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null)"
            echo "boot_id=$boot_id"
            echo "uptime_seconds=${up:-unknown}"
            echo "boot_completed=$(getprop sys.boot_completed 2>/dev/null)"
            echo "gapps_state=$(getprop persist.sys.mouklis.gapps_state 2>/dev/null)"
            echo "evidence=runtime_watcher"
            [ -n "$source_line" ] && echo "source=$source_line"
        } >"$CURRENT_SHUTDOWN" 2>/dev/null || return 1
        chmod 0644 "$CURRENT_SHUTDOWN" >/dev/null 2>&1 || :
        sync
    fi
    return 0
}

runtime_watch() {
    local boot_id line up size pre_pid count=0
    boot_id=$(current_boot_id)

    mkdir -p "$BASE_DIR" >/dev/null 2>&1 || return 1
    chmod 0755 /data/local/mouklis "$BASE_DIR" >/dev/null 2>&1 || :
    rm -rf "$BASE_DIR/.framework_restart_monitor.lock" >/dev/null 2>&1 || :

    # Aaropa clears the previous finalized internal boot report after archiving it when a new
    # kernel boot id starts. Remove the emulated-storage mirror too; otherwise a failed/delayed
    # export could leave Diagnostics reading a valid but stale previous-boot report.
    if [ ! -f "$INTERNAL_REPORT" ]; then
        rm -f "$EXPORT_REPORT" "$EXPORT_TMP" >/dev/null 2>&1 || :
    fi

    # Aaropa clears watchdog_current.txt when a new kernel boot id starts.
    # Remove the exported live copy too, otherwise Diagnostics could accidentally
    # show a watchdog bundle from the previous boot as current evidence.
    if [ ! -f "$CURRENT_WATCHDOG" ]; then
        rm -f "$WATCHDOG_EXPORT" "$WATCHDOG_EXPORT_TMP" >/dev/null 2>&1 || :
    fi

    if [ ! -f "$CURRENT_RUNTIME" ]; then
        {
            echo "MouklisOS runtime incident journal"
            echo "boot_id=$boot_id"
            echo "started=$(date '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null)"
        } >"$CURRENT_RUNTIME" 2>/dev/null || return 1
        chmod 0644 "$CURRENT_RUNTIME" 2>/dev/null || :
    fi

    logcat -b main -b system -b crash -b events -v threadtime 2>/dev/null | while IFS= read -r line; do
        case "$line" in
            *"WATCHDOG KILLING SYSTEM PROCESS"*|*system_server_pre_watchdog*|*system_server_watchdog*|*system_server*watchdog*|*Watchdog*system_server*|*"Service 'zygote' onrestart"*|*zygote*restart*|*binder*"failed reply"*|*"FATAL EXCEPTION:"*|*"Fatal signal "*|*"ANR in "*|*"tombstone written to"*|*ShutdownThread*|*sys.powerctl*)
                up=$(current_uptime)
                printf '[uptime %ss] %s\n' "${up:-?}" "$line" >>"$CURRENT_RUNTIME" 2>/dev/null || :

                case "$line" in
                    *system_server_pre_watchdog*)
                        pre_pid=$(system_server_pid)
                        schedule_watchdog_capture "pre_watchdog" "$line" 0
                        schedule_framework_restart_monitor "$pre_pid" "$line"
                        ;;
                    *"WATCHDOG KILLING SYSTEM PROCESS"*)
                        # Delay the second snapshot so DropBox/ANR writers and the
                        # restarted framework can flush the final Watchdog evidence.
                        schedule_watchdog_capture "watchdog_kill" "$line" 15
                        ;;
                esac

                case "$line" in
                    *"ShutdownThread: Sending shutdown broadcast"*|*"ShutdownThread: Shutting down activity manager"*|*sys.powerctl*)
                        record_observed_shutdown "$line" >/dev/null 2>&1 || :
                        ;;
                esac

                count=$((count + 1))
                if [ "$count" -ge 80 ]; then
                    count=0
                    size=$(wc -c <"$CURRENT_RUNTIME" 2>/dev/null)
                    if [ -n "$size" ] && [ "$size" -gt "$RUNTIME_MAX_BYTES" ]; then
                        tail -n 1200 "$CURRENT_RUNTIME" >"$CURRENT_RUNTIME.new" 2>/dev/null && \
                            mv -f "$CURRENT_RUNTIME.new" "$CURRENT_RUNTIME" 2>/dev/null || :
                    fi
                fi
                ;;
        esac
    done
}

record_shutdown() {
    local reason boot_id up
    mkdir -p "$BASE_DIR" >/dev/null 2>&1 || return 1

    reason=$(getprop sys.powerctl 2>/dev/null)
    boot_id=$(current_boot_id)
    up=$(current_uptime)

    {
        echo "reason=${reason:-unknown}"
        echo "requested_epoch=$(date +%s 2>/dev/null)"
        echo "requested=$(date '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null)"
        echo "boot_id=$boot_id"
        echo "uptime_seconds=${up:-unknown}"
        echo "boot_completed=$(getprop sys.boot_completed 2>/dev/null)"
        echo "gapps_state=$(getprop persist.sys.mouklis.gapps_state 2>/dev/null)"
    } >"$CURRENT_SHUTDOWN" 2>/dev/null || return 1
    chmod 0644 "$CURRENT_SHUTDOWN" >/dev/null 2>&1 || :

    {
        echo "[shutdown marker uptime ${up:-?}s] sys.powerctl=${reason:-unknown}"
        logcat -b main -b system -b crash -d -v threadtime 2>/dev/null \
            | grep -Ei 'WATCHDOG KILLING SYSTEM PROCESS|system_server_pre_watchdog|system_server_watchdog|Watchdog.*system_server|system_server.*Watchdog|comm=.?watchdog|zygote.*restart|Service .zygote. onrestart|binder: send failed reply|FATAL EXCEPTION:|Fatal signal [0-9]+|ANR in |tombstone written to|ShutdownThread|sys.powerctl' \
            | tail -n 120
        dmesg 2>/dev/null \
            | grep -Ei 'watchdog|panic|oops|lockup|error|fail|avc:|denied' \
            | tail -n 100
    } >>"$CURRENT_RUNTIME" 2>/dev/null || :

    sync
    klog "Clean power request recorded: ${reason:-unknown}"
    return 0
}

case "$1" in
    finalize|"")
        sleep 2
        finalize_report
        exit $?
        ;;
    watch)
        runtime_watch
        exit $?
        ;;
    shutdown)
        record_shutdown
        exit $?
        ;;
    watchdog-snapshot)
        capture_watchdog_snapshot "manual" "manual Diagnostics snapshot request" 0
        exit $?
        ;;
    *)
        klog "Unknown command: $1"
        exit 2
        ;;
esac
