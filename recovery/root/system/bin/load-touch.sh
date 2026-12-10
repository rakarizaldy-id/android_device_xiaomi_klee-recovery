#!/system/bin/sh
# Dynamic touchscreen loader for POCO X8 Pro / Redmi Turbo 5 (klee, Novatek NT38771).
# 1. Fast path: load bundled stock GKI 6.6 modules immediately (<50ms on stock kernel).
# 2. Universal path: if kernel vermagic differs (HyperOS 4, Android 17, custom/KSU kernel,
#    or ROM port), wait for active slot's /dev/block/mapper/vendor_dlkm and insmod matching
#    touch modules directly from the booted ROM (YARP gui2 picks up /dev/input via inotify).

LOG_TAG="load-touch"
log_msg() {
    log -t "$LOG_TAG" "$1"
}

touch_ready() {
    [ -d /sys/module/nt38771_touch_klee ] && return 0
    for d in /sys/module/*touch*; do
        [ -d "$d" ] && [ "$d" != "/sys/module/xiaomi_touch_klee" ] && return 0
    done
    return 1
}

load_from_dir() {
    dir="$1"
    [ -d "$dir" ] || return 1

    # Load optional miev dependency first if present and not yet loaded
    if [ ! -d /sys/module/miev ] && [ -f "$dir/miev.ko" ]; then
        insmod "$dir/miev.ko" 2>/dev/null
    fi

    # xiaomi_touch MUST load before the panel IC touch driver
    if [ ! -d /sys/module/xiaomi_touch_klee ]; then
        if [ -f "$dir/xiaomi_touch_klee.ko" ]; then
            insmod "$dir/xiaomi_touch_klee.ko" 2>/dev/null
        else
            for ko in "$dir"/xiaomi_touch*.ko; do
                [ -f "$ko" ] && insmod "$ko" 2>/dev/null
            done
        fi
    fi

    # Load Novatek NT38771 driver (or any klee touch IC driver shipped by future ROMs)
    if [ -f "$dir/nt38771_touch_klee.ko" ]; then
        insmod "$dir/nt38771_touch_klee.ko" 2>/dev/null && return 0
    fi
    for ko in "$dir"/*touch*.ko; do
        [ -f "$ko" ] || continue
        case "$ko" in
            */xiaomi_touch*) continue ;;
        esac
        insmod "$ko" 2>/dev/null && return 0
    done

    touch_ready
}

# 0. Already loaded by first-stage PLATFORM modules.load.recovery?
if touch_ready; then
    log_msg "Touchscreen driver already loaded"
    exit 0
fi

# 1. Try PLATFORM /lib/modules first (in case a ROM port placed touch modules there)
if load_from_dir /lib/modules; then
    log_msg "Loaded touchscreen driver from /lib/modules"
    exit 0
fi

# 2. Fast path: try bundled stock modules (instant on stock GKI 6.6.102 kernel)
if load_from_dir /vendor/lib/modules; then
    log_msg "Loaded bundled touchscreen driver from /vendor/lib/modules"
    exit 0
fi

# 3. Universal fallback: kernel vermagic differs (custom kernel / HyperOS 4 / Android 17 / ROM port).
#    Wait for recovery to map super logical partitions and load matching .ko from active vendor_dlkm.
log_msg "Bundled touch modules rejected by kernel ($(uname -r)); waiting for vendor_dlkm..."
SLOT=$(getprop ro.boot.slot_suffix)
DLKM_DEV="/dev/block/mapper/vendor_dlkm${SLOT}"
ODM_DEV="/dev/block/mapper/odm${SLOT}"

i=0
while [ ! -e "$DLKM_DEV" ]; do
    if [ -e "/dev/block/mapper/vendor_dlkm" ]; then
        DLKM_DEV="/dev/block/mapper/vendor_dlkm"
        ODM_DEV="/dev/block/mapper/odm"
        break
    fi
    if [ $i -ge 60 ]; then
        log_msg "Timed out waiting for $DLKM_DEV"
        exit 1
    fi
    sleep 0.5
    i=$((i + 1))
done

TMP_MNT=/tmp/load-touch
mkdir -p "$TMP_MNT/vendor_dlkm" "$TMP_MNT/odm"

# If the booted ROM ships updated touch firmware in /odm/firmware, stage it before insmod
if [ -e "$ODM_DEV" ] && mount -o ro "$ODM_DEV" "$TMP_MNT/odm" 2>/dev/null; then
    for fw in "$TMP_MNT/odm/firmware"/*touch*.bin "$TMP_MNT/odm/firmware"/novatek_*.bin; do
        [ -f "$fw" ] || continue
        cp -f "$fw" /odm/firmware/ 2>/dev/null
        cp -f "$fw" /vendor/firmware/ 2>/dev/null
    done
    umount "$TMP_MNT/odm" 2>/dev/null
fi

if mount -o ro "$DLKM_DEV" "$TMP_MNT/vendor_dlkm" 2>/dev/null; then
    if load_from_dir "$TMP_MNT/vendor_dlkm/lib/modules"; then
        log_msg "Loaded matching touchscreen driver dynamically from $DLKM_DEV"
    else
        log_msg "Failed to load touchscreen driver from $DLKM_DEV"
    fi
    umount "$TMP_MNT/vendor_dlkm" 2>/dev/null
else
    log_msg "Failed to mount $DLKM_DEV read-only"
fi

rmdir "$TMP_MNT/vendor_dlkm" "$TMP_MNT/odm" "$TMP_MNT" 2>/dev/null
exit 0
