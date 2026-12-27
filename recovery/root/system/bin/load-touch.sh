#!/system/bin/sh
# Dynamic touchscreen, Xiaomi THP, and haptic module loader for POCO X8 Pro (klee).
# 1. Fast path: load bundled stock GKI 6.6 modules immediately (<50ms on stock kernel).
# 2. Universal path: if kernel vermagic differs (HyperOS 4, Android 17, custom/KSU kernel,
#    or ROM port), wait for active slot's /dev/block/mapper/vendor_dlkm and insmod matching
#    touch & haptic modules directly from the booted ROM (YARP gui2 picks up /dev/input via inotify).
# 3. Prepare /dev/xiaomi-touch and trigger klee-touch-report (libtouchreport.so THP daemon).

LOG_TAG="load-touch"

log_msg() {
    log -t "$LOG_TAG" "$1"
}

log_msg "Starting hardware module loader (kernel=$(uname -r))"

# Ensure kernel firmware loader locates /odm/firmware (touch & haptic firmware)
[ -w /proc/sys/kernel/firmware_config/force_sysfs_fallback ] && \
    echo 1 > /proc/sys/kernel/firmware_config/force_sysfs_fallback 2>/dev/null
[ -w /sys/module/firmware_class/parameters/path ] && \
    echo "/odm/firmware,/vendor/firmware" > /sys/module/firmware_class/parameters/path 2>/dev/null

touch_driver_loaded() {
    # Never wildcard /sys/module/*touch* — built-in kernel modules (e.g. hid_multitouch)
    # cause false positives and skip insmod on universal-installer.zip!
    if [ -d /sys/module/nt38771_touch_klee ] && [ -e /dev/xiaomi-touch ]; then
        return 0
    fi
    if [ -e /dev/xiaomi-touch ] && \
       grep -q "NVTCapacitiveTouchScreen" /proc/bus/input/devices 2>/dev/null; then
        return 0
    fi
    return 1
}

try_insmod() {
    ko="$1"
    [ -f "$ko" ] || return 1
    out=$(insmod "$ko" 2>&1)
    rc=$?
    if [ $rc -eq 0 ]; then
        log_msg "insmod OK: $ko"
        return 0
    fi
    log_msg "insmod FAIL ($rc): $ko: $out"
    return $rc
}

load_from_dir() {
    dir="$1"
    [ -d "$dir" ] || return 1

    # Load optional miev dependency first if present and not yet loaded
    if [ ! -d /sys/module/miev ] && [ -f "$dir/miev.ko" ]; then
        try_insmod "$dir/miev.ko"
    fi

    # xiaomi_touch MUST load before the panel IC touch driver
    if [ ! -d /sys/module/xiaomi_touch_klee ] && [ ! -d /sys/module/xiaomi_touch_dash ]; then
        if [ -f "$dir/xiaomi_touch_klee.ko" ]; then
            try_insmod "$dir/xiaomi_touch_klee.ko"
        else
            for ko in "$dir"/xiaomi_touch*.ko; do
                [ -f "$ko" ] && try_insmod "$ko" && break
            done
        fi
    fi

    # Load Novatek NT38771 driver (or any klee touch IC driver shipped by future ROMs)
    if [ -f "$dir/nt38771_touch_klee.ko" ]; then
        try_insmod "$dir/nt38771_touch_klee.ko" && return 0
    fi
    for ko in "$dir"/*touch*.ko; do
        [ -f "$ko" ] || continue
        case "$ko" in
            */xiaomi_touch*) continue ;;
        esac
        try_insmod "$ko" && return 0
    done

    touch_driver_loaded
}

mount_ro() {
    mount -t erofs -o ro "$1" "$2" 2>/dev/null && return 0
    mount -t ext4 -o ro "$1" "$2" 2>/dev/null && return 0
    mount -t f2fs -o ro "$1" "$2" 2>/dev/null && return 0
    mount -o ro "$1" "$2" 2>/dev/null && return 0
    return 1
}

load_haptic_from_dir() {
    dir="$1"
    [ -d "$dir" ] || return 1
    [ -d /sys/module/haptic ] && return 0
    [ -f "$dir/haptic.ko" ] && try_insmod "$dir/haptic.ko" && return 0
    return 1
}

# Step 1: Ensure touch & haptic kernel drivers are loaded
load_haptic_from_dir /system/lib/modules || true

if touch_driver_loaded; then
    log_msg "Touchscreen kernel driver already loaded"
elif load_from_dir /lib/modules; then
    log_msg "Loaded touchscreen driver from /lib/modules"
elif load_from_dir /system/lib/modules; then
    log_msg "Loaded bundled touchscreen driver from /system/lib/modules"
else
    # Universal fallback: kernel vermagic differs (custom kernel / HyperOS 4 / Android 17 / ROM port).
    # Wait for recovery to map super logical partitions and load matching .ko from vendor_dlkm.
    # Mapper suffix may differ from ro.boot.slot_suffix when super only populated the other slot.
    log_msg "Bundled touch modules rejected by kernel ($(uname -r)); waiting for vendor_dlkm..."
    SLOT=$(getprop ro.boot.slot_suffix)
    case "$SLOT" in
        _a|_b|"") ;;
        a|b) SLOT="_$SLOT" ;;
    esac
    case "$SLOT" in
        _a) OTHER="_b" ;;
        _b) OTHER="_a" ;;
        *) OTHER="" ;;
    esac

    mapper_ready() {
        [ -e "$1" ] || return 1
        sz=""
        if command -v blockdev >/dev/null 2>&1; then
            sz=$(blockdev --getsize64 "$1" 2>/dev/null)
        fi
        case "$sz" in
            ''|*[!0-9]*) return 0 ;;
            0) return 1 ;;
            *) return 0 ;;
        esac
    }

    set_touch_mapper_paths() {
        DLKM_DEV="/dev/block/mapper/vendor_dlkm${1}"
        ODM_DEV="/dev/block/mapper/odm${1}"
        RESOLVED_SUFFIX="$1"
    }

    dlkm_ready() {
        mapper_ready "/dev/block/mapper/vendor_dlkm${1}"
    }

    RESOLVED_SUFFIX=""
    DLKM_DEV="/dev/block/mapper/vendor_dlkm${SLOT}"
    ODM_DEV="/dev/block/mapper/odm${SLOT}"

    i=0
    fallback_seen=0
    while :; do
        if dlkm_ready "$SLOT"; then
            set_touch_mapper_paths "$SLOT"
            break
        fi
        if [ -e "/dev/block/mapper/vendor_dlkm${SLOT}" ] && ! dlkm_ready "$SLOT"; then
            log_msg "vendor_dlkm${SLOT} is zero-length; checking other logical names"
            break
        fi
        if dlkm_ready "$OTHER" || dlkm_ready ""; then
            fallback_seen=1
        fi
        if [ -z "$SLOT" ] && { dlkm_ready "_a" || dlkm_ready "_b"; }; then
            fallback_seen=1
        fi
        if [ "$fallback_seen" -eq 1 ] && [ $i -ge 8 ]; then
            log_msg "Active slot vendor_dlkm${SLOT} unavailable; falling back to other populated logical names"
            break
        fi
        if [ $i -ge 80 ]; then
            log_msg "Timed out waiting for vendor_dlkm${SLOT} (boot slot=$SLOT)"
            break
        fi
        sleep 0.25
        i=$((i + 1))
    done

    if ! dlkm_ready "$SLOT"; then
        for suf in "$OTHER" ""; do
            [ "$suf" = "$SLOT" ] && continue
            if [ -z "$SLOT" ] && [ -z "$suf" ]; then
                continue
            fi
            if dlkm_ready "$suf"; then
                set_touch_mapper_paths "$suf"
                log_msg "Resolved vendor_dlkm mapper suffix=${suf:-none} (boot slot=${SLOT:-none}): $DLKM_DEV odm=$ODM_DEV"
                break
            fi
        done
        # Non-A/B boot with empty slot: also probe _a/_b if unsuffixed is absent.
        if ! mapper_ready "$DLKM_DEV" && [ -z "$SLOT" ]; then
            for suf in _a _b; do
                if dlkm_ready "$suf"; then
                    set_touch_mapper_paths "$suf"
                    log_msg "Resolved vendor_dlkm mapper suffix=$suf (boot slot=none): $DLKM_DEV odm=$ODM_DEV"
                    break
                fi
            done
        fi
    else
        log_msg "Using vendor_dlkm mapper $DLKM_DEV (boot slot=${SLOT:-none})"
    fi

    if ! mapper_ready "$DLKM_DEV"; then
        log_msg "No populated vendor_dlkm mapper found (boot slot=${SLOT:-none}; tried ${SLOT:-unsuffixed}, ${OTHER:-none}, unsuffixed)"
    fi

    TMP_MNT=/tmp/load-touch-mnt
    mkdir -p "$TMP_MNT/vendor_dlkm" "$TMP_MNT/odm"

    # If the booted ROM ships updated touch firmware/THP assets in /odm, overlay them before insmod
    if [ -e "$ODM_DEV" ] && mount_ro "$ODM_DEV" "$TMP_MNT/odm"; then
        mkdir -p /odm/firmware /system/lib64/thp 2>/dev/null
        for fw in "$TMP_MNT/odm/firmware"/*touch*.bin "$TMP_MNT/odm/firmware"/novatek_*.bin \
                  "$TMP_MNT/odm/firmware"/p10_nova_*_thp_config.ini "$TMP_MNT/odm/firmware"/*.tflite; do
            [ -f "$fw" ] || continue
            cp -f "$fw" /odm/firmware/ 2>/dev/null
        done
        for lib in "$TMP_MNT/odm/lib64"/libtouchreport*.so "$TMP_MNT/odm/lib64"/libtensorflowlite_touch_c.so; do
            [ -f "$lib" ] || continue
            cp -f "$lib" /system/lib64/thp/ 2>/dev/null
        done
        umount "$TMP_MNT/odm" 2>/dev/null
    fi

    if [ -e "$DLKM_DEV" ] && mount_ro "$DLKM_DEV" "$TMP_MNT/vendor_dlkm"; then
        if load_from_dir "$TMP_MNT/vendor_dlkm/lib/modules"; then
            log_msg "Loaded matching touchscreen driver dynamically from $DLKM_DEV"
        else
            log_msg "Failed to load touchscreen driver from $DLKM_DEV"
        fi
        load_haptic_from_dir "$TMP_MNT/vendor_dlkm/lib/modules" || true
        umount "$TMP_MNT/vendor_dlkm" 2>/dev/null
    else
        log_msg "Failed to mount $DLKM_DEV read-only"
    fi

    rmdir "$TMP_MNT/vendor_dlkm" "$TMP_MNT/odm" "$TMP_MNT" 2>/dev/null
fi

# Step 2: Wait for /dev/xiaomi-touch and NVTCapacitiveTouchScreen input device
i=0
while [ $i -lt 40 ]; do
    if [ -e /dev/xiaomi-touch ] && \
       grep -q "NVTCapacitiveTouchScreen" /proc/bus/input/devices 2>/dev/null; then
        break
    fi
    sleep 0.25
    i=$((i + 1))
done

# Step 3: Prepare THP runtime paths, permissions, and trigger klee-touch-report service
mkdir -p /data/vendor/touch /data/vendor/bsplog/touch /mnt/vendor/persist/touch 2>/dev/null || true
[ -e /dev/xiaomi-touch ] && chmod 0666 /dev/xiaomi-touch 2>/dev/null
[ -e /sys/class/touch/touch_dev/enable_touch_raw ] && \
    echo 0 > /sys/class/touch/touch_dev/enable_touch_raw 2>/dev/null

if [ -x /system/bin/klee_touch_report ] && { [ -f /system/lib64/thp/libtouchreport.so ] || [ -f /odm/lib64/libtouchreport.so ]; }; then
    setprop klee.touch.ready 1
else
    log_msg "WARN: missing klee_touch_report or libtouchreport.so"
fi

exit 0
