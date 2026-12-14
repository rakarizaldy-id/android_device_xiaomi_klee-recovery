#!/system/bin/sh
# Reads real security patch, OS release, first API level, crypto props, active Weaver
# backend (NXP eSE vs Xiaomi MiWeaver), and matching MiTEE TAs from the installed ROM
# (/system, /vendor, /odm on the active A/B slot) before signaling crypto.ready=1.
# Works across HyperOS 3 Global, HyperOS 4 CN, and Android 16/17 ROMs without rebuilding.

TMP_MNT=/tmp/prepare-crypto
TA_STAGE=/tmp/klee-ta-stage
RESETPROP=/system/bin/resetprop
[ -x "$RESETPROP" ] || RESETPROP=/sbin/resetprop

log_msg() {
    log -t prepare-crypto "$1"
}

SLOT=$(getprop ro.boot.slot_suffix)
case "$SLOT" in
    _a|_b|"") ;;
    a|b) SLOT="_$SLOT" ;;
esac
SYSTEM_DEV="/dev/block/mapper/system${SLOT}"
VENDOR_DEV="/dev/block/mapper/vendor${SLOT}"
ODM_DEV="/dev/block/mapper/odm${SLOT}"

i=0
while [ ! -e "$SYSTEM_DEV" ] || [ ! -e "$VENDOR_DEV" ]; do
    if [ -e "/dev/block/mapper/system" ] && [ -e "/dev/block/mapper/vendor" ]; then
        SYSTEM_DEV="/dev/block/mapper/system"
        VENDOR_DEV="/dev/block/mapper/vendor"
        ODM_DEV="/dev/block/mapper/odm"
        break
    fi
    if [ $i -ge 40 ]; then
        log_msg "Timed out waiting for mapper devices (slot=$SLOT); falling back to build defaults"
        setprop klee.weaver.mode nxp
        setprop crypto.ready 1
        exit 0
    fi
    sleep 0.2
    i=$((i + 1))
done

mount_ro() {
    mount -t erofs -o ro "$1" "$2" 2>/dev/null || \
    mount -t ext4 -o ro "$1" "$2" 2>/dev/null || \
    mount -o ro "$1" "$2" 2>/dev/null
}

mkdir -p "$TMP_MNT/system" "$TMP_MNT/vendor" "$TMP_MNT/odm"
if ! mount_ro "$SYSTEM_DEV" "$TMP_MNT/system" || \
   ! mount_ro "$VENDOR_DEV" "$TMP_MNT/vendor"; then
    log_msg "Read-only mount of $SYSTEM_DEV / $VENDOR_DEV failed; falling back"
    umount "$TMP_MNT/system" 2>/dev/null
    umount "$TMP_MNT/vendor" 2>/dev/null
    rmdir "$TMP_MNT/system" "$TMP_MNT/vendor" "$TMP_MNT/odm" "$TMP_MNT" 2>/dev/null
    setprop klee.weaver.mode nxp
    setprop crypto.ready 1
    exit 0
fi

ODM_MOUNTED=0
if [ -e "$ODM_DEV" ] && mount_ro "$ODM_DEV" "$TMP_MNT/odm"; then
    ODM_MOUNTED=1
fi

if [ -f "$TMP_MNT/system/system/build.prop" ]; then
    SYSTEM_PROP="$TMP_MNT/system/system/build.prop"
else
    SYSTEM_PROP="$TMP_MNT/system/build.prop"
fi
VENDOR_PROP="$TMP_MNT/vendor/build.prop"

BUILD_PATCH=$(grep -m1 '^ro\.build\.version\.security_patch=' "$SYSTEM_PROP" 2>/dev/null | cut -d= -f2)
RELEASE=$(grep -m1 '^ro\.build\.version\.release=' "$SYSTEM_PROP" 2>/dev/null | cut -d= -f2)
VENDOR_PATCH=$(grep -E '^ro\.vendor\.build\.security_patch=' "$VENDOR_PROP" 2>/dev/null | tail -n1 | cut -d= -f2)
FIRST_API=$(grep -hE '^ro\.product\.first_api_level=' "$VENDOR_PROP" "$SYSTEM_PROP" 2>/dev/null | tail -n1 | cut -d= -f2)
[ -n "$FIRST_API" ] || FIRST_API=36

ROM_PROPS=""
for prop in ro.crypto.volume.filenames_mode ro.crypto.volume.contents_mode \
            ro.crypto.volume.options ro.crypto.dm_default_key.options_format.version \
            ro.crypto.set_dun ro.crypto.allow_encrypt_override; do
    val=$(grep -E "^${prop}=" "$VENDOR_PROP" 2>/dev/null | tail -n1 | cut -d= -f2-)
    [ -n "$val" ] && ROM_PROPS="$ROM_PROPS ${prop}=${val}"
done

# Detect installed ROM Weaver backend:
# - HyperOS CN / Android 17 / port ROMs: MiTEE MiWeaver (android.hardware.weaver)
# - HyperOS Global (POCO X8 Pro): NXP eSE Weaver (android.hardware.weaver-service.nxp)
WEAVER_MODE="nxp"
if [ -f "$TMP_MNT/odm/bin/hw/android.hardware.weaver" ] || \
   [ -f "$TMP_MNT/vendor/bin/hw/android.hardware.weaver" ] || \
   [ -f "$TMP_MNT/vendor/odm/bin/hw/android.hardware.weaver" ]; then
    WEAVER_MODE="miweaver"
elif [ -f "$TMP_MNT/vendor/bin/hw/android.hardware.weaver-service.nxp" ]; then
    WEAVER_MODE="nxp"
fi

# Stage the installed ROM's matching MiTEE crypto TAs before unmounting /vendor
rm -rf "$TA_STAGE" 2>/dev/null
STAGED_TAS=0
if [ -d "$TMP_MNT/vendor/mitee/ta" ]; then
    mkdir -p "$TA_STAGE"
    for ta in 2e8fade5-0c7a-46cc-810e6468baee66b9.ta \
              4d573443-6a56-4272-ac6f2425af9ef9bb.ta \
              8aaaf201-2460-0000-aabbccdd00000006.ta \
              8aaaf201-2460-0010-aabbccdd00000006.ta \
              dba51a17-0563-11e7-93b16fa7b0071a51.ta; do
        if [ -f "$TMP_MNT/vendor/mitee/ta/$ta" ]; then
            cp -f "$TMP_MNT/vendor/mitee/ta/$ta" "$TA_STAGE/$ta" 2>/dev/null && \
                STAGED_TAS=$((STAGED_TAS + 1))
        fi
    done
fi

[ "$ODM_MOUNTED" -eq 1 ] && umount "$TMP_MNT/odm" 2>/dev/null
umount "$TMP_MNT/system" 2>/dev/null
umount "$TMP_MNT/vendor" 2>/dev/null
rmdir "$TMP_MNT/system" "$TMP_MNT/vendor" "$TMP_MNT/odm" "$TMP_MNT" 2>/dev/null

for kv in $ROM_PROPS; do
    "$RESETPROP" "${kv%%=*}" "${kv#*=}"
done

[ -n "$BUILD_PATCH" ] && "$RESETPROP" ro.build.version.security_patch "$BUILD_PATCH"
[ -n "$VENDOR_PATCH" ] && "$RESETPROP" ro.vendor.build.security_patch "$VENDOR_PATCH"
[ -n "$RELEASE" ] && "$RESETPROP" ro.build.version.release "$RELEASE"
[ -n "$FIRST_API" ] && "$RESETPROP" ro.product.first_api_level "$FIRST_API"

if [ -f /prop.default ]; then
    [ -n "$BUILD_PATCH" ] && sed -i "s/^ro\.build\.version\.security_patch=.*/ro.build.version.security_patch=$BUILD_PATCH/" /prop.default
    [ -n "$VENDOR_PATCH" ] && sed -i "s/^ro\.vendor\.build\.security_patch=.*/ro.vendor.build.security_patch=$VENDOR_PATCH/" /prop.default
    [ -n "$RELEASE" ] && sed -i "s/^ro\.build\.version\.release=.*/ro.build.version.release=$RELEASE/" /prop.default
    [ -n "$FIRST_API" ] && sed -i "s/^ro\.product\.first_api_level=.*/ro.product.first_api_level=$FIRST_API/" /prop.default
fi

log_msg "Synced slot=$SLOT release=$RELEASE patch=$BUILD_PATCH vendor_patch=$VENDOR_PATCH first_api=$FIRST_API weaver=$WEAVER_MODE staged_tas=$STAGED_TAS"

# Wait until recovery finishes its initial /vendor & /odm probe (fstab.additional=1) and
# unmounts them so ramdisk /vendor/bin/hw/*, /odm/bin/hw/* (required by mitee.ko auth_ca_name),
# and /vendor/mitee/ta/* are never shadowed or killed during startup.
w=0
while [ "$(getprop fstab.additional)" != "1" ] && [ $w -lt 30 ]; do
    sleep 0.1
    w=$((w + 1))
done
u=0
while grep -qE ' /(vendor|odm) ' /proc/mounts 2>/dev/null && [ $u -lt 30 ]; do
    sleep 0.1
    u=$((u + 1))
done

# Atomically install staged ROM TAs into rootfs /vendor/mitee/ta/ once /vendor is unmounted
if [ -d "$TA_STAGE" ] && ! grep -qE ' /vendor ' /proc/mounts 2>/dev/null; then
    for ta in "$TA_STAGE"/*.ta; do
        [ -f "$ta" ] || continue
        base="${ta##*/}"
        cp -f "$ta" "/vendor/mitee/ta/${base}.tmp" 2>/dev/null && \
            chmod 0644 "/vendor/mitee/ta/${base}.tmp" 2>/dev/null && \
            mv -f "/vendor/mitee/ta/${base}.tmp" "/vendor/mitee/ta/${base}" 2>/dev/null
    done
fi
rm -rf "$TA_STAGE" 2>/dev/null

log_msg "Setting klee.weaver.mode=$WEAVER_MODE and crypto.ready=1 (waited ${w}00ms for fstab, ${u}00ms for /vendor|/odm unmount)"
setprop klee.weaver.mode "$WEAVER_MODE"
setprop crypto.ready 1
