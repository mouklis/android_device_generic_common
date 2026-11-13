#!/system/bin/sh
# MouklisOS Logic Script - Smart Filter & UI Visibility Fix

TEMP_ZIP="/sdcard/houdini_downloaded.zip"
TEMP_SFS="/sdcard/houdini_installer.sfs"

SECURE_DIR="/data/local/mouklis"
SECURE_FOLDER="$SECURE_DIR/houdini"
SECURE_FILE="$SECURE_DIR/houdini.sfs"
MOUNT_POINT="/mnt/houdini"

log() {
    echo "MOUKLIS_ENGINE: $1" > /dev/kmsg
}

install_engine() {
    log "INSTALLATION REQUESTED..."
    mkdir -p "$SECURE_DIR"

    if [ -f "$TEMP_ZIP" ]; then
        log "ZIP detected. Extracting to temporary zone..."
        TMP_EXTRACT="/data/local/tmp/houdini_extract"
        
        rm -rf "$TMP_EXTRACT"
        mkdir -p "$TMP_EXTRACT"
        
        unzip -q -o "$TEMP_ZIP" -d "$TMP_EXTRACT"
        
        if [ $? -eq 0 ]; then
            log "ZIP extracted. Searching for core folders..."
            rm -rf "$SECURE_FOLDER"
            mkdir -p "$SECURE_FOLDER"
            
            SYS_DIR=$(find "$TMP_EXTRACT" -type d -name "lib" | head -n 1 | xargs dirname)
            
            if [ -n "$SYS_DIR" ]; then
                log "Core found. Restructuring to match Golden SFS..."
                
                [ -d "$SYS_DIR/bin" ] && mv "$SYS_DIR/bin" "$SECURE_FOLDER/"
                [ -d "$SYS_DIR/etc" ] && mv "$SYS_DIR/etc" "$SECURE_FOLDER/"
                [ -d "$SYS_DIR/lib" ] && mv "$SYS_DIR/lib" "$SECURE_FOLDER/"
                [ -d "$SYS_DIR/lib64" ] && mv "$SYS_DIR/lib64" "$SECURE_FOLDER/"
                
                log "Fixing Linux execution permissions..."
                chmod -R 755 "$SECURE_FOLDER/bin"
                chmod -R 755 "$SECURE_FOLDER/lib"
                chmod -R 755 "$SECURE_FOLDER/lib64"
                
                log "Smart filtering completed successfully."
                rm -f "$TEMP_ZIP"
            else
                log "Error: Valid engine structure not found."
            fi
        else
            log "Extraction failed! Corrupted ZIP."
        fi
        rm -rf "$TMP_EXTRACT"

    elif [ -f "$TEMP_SFS" ]; then
        log "SFS file detected. Securing Golden File..."
        mv "$TEMP_SFS" "$SECURE_FILE"
        chmod 644 "$SECURE_FILE"
        
    else
        log "Error: No installer file found."
        setprop sys.mouklis.start_install 0
        return
    fi
    
    # [الحل هنا]: إعطاء صلاحية "الرؤية" لتطبيق الإعدادات لكي يظهر الزر الأحمر
    chmod 755 "$SECURE_DIR"
    [ -d "$SECURE_FOLDER" ] && chmod 755 "$SECURE_FOLDER"
    
    setprop sys.mouklis.start_install 0
    log "Installation done. Rebooting system now..."
    sleep 3
    reboot
}

mount_and_activate() {
    log "Starting Early Activation..."
    mkdir -p $MOUNT_POINT
    
    if [ -f "$SECURE_FILE" ]; then
        log "Mounting Golden SFS..."
        mount -t squashfs -o loop "$SECURE_FILE" $MOUNT_POINT
        if [ $? -ne 0 ]; then mount -o loop "$SECURE_FILE" $MOUNT_POINT; fi
        H_PATH="$MOUNT_POINT"
    elif [ -d "$SECURE_FOLDER/lib" ]; then
        log "Using restructured Smart Folder..."
        H_PATH="$SECURE_FOLDER"
    else
        log "No engine found. Skipping activation."
        return
    fi

    if [ ! -d /proc/sys/fs/binfmt_misc ]; then mount -t binfmt_misc binfmt_misc /proc/sys/fs/binfmt_misc; fi

    if [ -f "$H_PATH/bin/houdini" ]; then
        echo ':arm_dyn:M::\x7fELF\x01\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x03\x00\x28\x00:\xff\xff\xff\xff\xff\xff\xff\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:'$H_PATH'/bin/houdini:' > /proc/sys/fs/binfmt_misc/register
    fi
    if [ -f "$H_PATH/bin/houdini64" ]; then
        echo ':arm64_dyn:M::\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00\x00\x00\x00\x00\x03\x00\xb7\x00:\xff\xff\xff\xff\xff\xff\xff\x00\xff\xff\xff\xff\xff\xff\xff\xff\xfe\xff\xff\xff:'$H_PATH'/bin/houdini64:' > /proc/sys/fs/binfmt_misc/register
    fi

    if [ -f "$H_PATH/lib/libhoudini.so" ]; then mount -o bind "$H_PATH/lib/libhoudini.so" /system/lib/libhoudini.so; fi
    if [ -f "$H_PATH/lib64/libhoudini.so" ]; then mount -o bind "$H_PATH/lib64/libhoudini.so" /system/lib64/libhoudini.so; fi
    if [ -d "$H_PATH/lib/arm" ]; then mount -o bind "$H_PATH/lib/arm" /system/lib/arm; fi
    if [ -d "$H_PATH/lib64/arm64" ]; then mount -o bind "$H_PATH/lib64/arm64" /system/lib64/arm64; fi

    setprop ro.dalvik.vm.native.bridge libhoudini.so
    setprop persist.sys.nativebridge 1
    log "Engine Fully Activated."
}

if [ "$(getprop sys.mouklis.start_install)" = "1" ]; then
    setenforce 0
    install_engine
    exit 0
fi

if [ "$(getprop sys.mouklis.remove_engine)" = "1" ]; then
    setenforce 0
    rm -rf "$SECURE_DIR"
    setprop persist.sys.nativebridge 0
    setprop sys.mouklis.remove_engine 0 
    log "Engine Removed. Rebooting..."
    sleep 2
    reboot
    exit 0
fi

setenforce 0
mount_and_activate
