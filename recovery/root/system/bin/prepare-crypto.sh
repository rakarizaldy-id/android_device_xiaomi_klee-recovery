#!/system/bin/sh
# Reads real security patch, OS release, first API level, and crypto props from the
# installed ROM (/system & /vendor on the active A/B slot) before signaling crypto.ready=1.
# Works across HyperOS 3, future HyperOS 4, and Android 16/17 custom ROMs without rebuilding.

TMP_MNT=/tmp/prepare-crypto
RESETPROP=/system/bin/resetprop
[ -x "$RESETPROP" ] || RESETPROP=/sbin/resetprop

log_msg() {
    log -t prepare-crypto "$1"
}

SLOT=$(getprop ro.boot.slot_suffix)
SYSTEM_DEV="/dev/block/mapper/system${SLOT}"
VENDOR_DEV="/dev/block/mapper/vendor${SLOT}"

i=0
while [ ! -e "$SYSTEM_DEV" ] || [ ! -e "$VENDOR_DEV" ]; do
    if [ -e "/dev/block/mapper/system" ] && [ -e "/dev/block/mapper/vendor" ]; then
        SYSTEM_DEV="/dev/block/mapper/system"
        VENDOR_DEV="/dev/block/mapper/vendor"
        break
    fi
    if [ $i -ge 40 ]; then
        log_msg "Timed out waiting for mapper devices (slot=$SLOT); falling back to build defaults"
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

mkdir -p "$TMP_MNT/system" "$TMP_MNT/vendor"
if ! mount_ro "$SYSTEM_DEV" "$TMP_MNT/system" || \
   ! mount_ro "$VENDOR_DEV" "$TMP_MNT/vendor"; then
    log_msg "Read-only mount of $SYSTEM_DEV / $VENDOR_DEV failed; falling back"
    umount "$TMP_MNT/system" 2>/dev/null
    umount "$TMP_MNT/vendor" 2>/dev/null
    rmdir "$TMP_MNT/system" "$TMP_MNT/vendor" "$TMP_MNT" 2>/dev/null
    setprop crypto.ready 1
    exit 0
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

umount "$TMP_MNT/system" 2>/dev/null
umount "$TMP_MNT/vendor" 2>/dev/null
rmdir "$TMP_MNT/system" "$TMP_MNT/vendor" "$TMP_MNT" 2>/dev/null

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

log_msg "Synced slot=$SLOT release=$RELEASE patch=$BUILD_PATCH vendor_patch=$VENDOR_PATCH first_api=$FIRST_API"

# Wait until recovery finishes its initial /vendor probe (fstab.additional=1) and
# unmounts /vendor so ramdisk /vendor/bin/hw/* (required by mitee.ko auth_ca_name)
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

log_msg "Setting crypto.ready=1 (waited ${w}00ms for fstab, ${u}00ms for /vendor unmount)"
setprop crypto.ready 1
