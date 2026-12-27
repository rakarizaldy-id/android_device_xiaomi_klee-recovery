#!/system/bin/sh
# Reads real security patch, OS release, first API level, crypto props, active Weaver
# backend (NXP eSE vs Xiaomi MiWeaver), and matching MiTEE TAs from the installed ROM
# (/system, /vendor, /odm) before signaling crypto.ready=1.
# Works across HyperOS 3 Global, HyperOS 4 CN, and Android 16/17 ROMs without rebuilding.
#
# Logical mapper names do not always match ro.boot.slot_suffix: recovery may populate
# system_a/vendor_a/odm_a from super while the device is booted on slot _b (or vice
# versa / unsuffixed). Resolve a paired mapper set from the active slot first, then
# the other slot, then unsuffixed names.

TMP_MNT=/tmp/prepare-crypto
TA_STAGE=/tmp/klee-ta-stage
RESETPROP=/system/bin/resetprop
[ -x "$RESETPROP" ] || RESETPROP=/sbin/resetprop

log_msg() {
    log -t prepare-crypto "$1"
}

normalize_slot() {
    case "$1" in
        _a|_b|"") printf '%s\n' "$1" ;;
        a|b) printf '_%s\n' "$1" ;;
        *) printf '%s\n' "$1" ;;
    esac
}

other_slot() {
    case "$1" in
        _a) printf '%s\n' "_b" ;;
        _b) printf '%s\n' "_a" ;;
        *) printf '%s\n' "" ;;
    esac
}

# Recovery ceiling props (99.87.36 / 2099-12-31) are not ROM identity. Prefer
# bootimage props, which come from the installed boot/init_boot image.
fallback_weaver_mode() {
    boot_rel=$(getprop ro.bootimage.build.version.release)
    boot_inc=$(getprop ro.bootimage.build.version.incremental)
    boot_fp=$(getprop ro.bootimage.build.fingerprint)
    boot_sdk=$(getprop ro.bootimage.build.version.sdk)
    log_msg "Fallback weaver probe: bootimage.release=${boot_rel:-unset} incremental=${boot_inc:-unset} sdk=${boot_sdk:-unset} fingerprint=${boot_fp:-unset}"

    case "$boot_rel" in
        17|17.*)
            printf '%s\n' "miweaver"
            return
            ;;
    esac
    case "$boot_sdk" in
        37|37.*)
            printf '%s\n' "miweaver"
            return
            ;;
    esac

    haystack="$boot_inc $boot_fp"
    case "$haystack" in
        *OS4*|*CNXM*|*HyperOS4*|*hyperos4*)
            printf '%s\n' "miweaver"
            return
            ;;
        *OS3*|*MIXM*)
            printf '%s\n' "nxp"
            return
            ;;
    esac

    # Stock Global HyperOS 3 remains the default when bootimage identity is unknown.
    printf '%s\n' "nxp"
}

fallback_crypto() {
    reason="$1"
    mode=$(fallback_weaver_mode)
    log_msg "$reason; falling back to build defaults (klee.weaver.mode=$mode)"
    setprop klee.weaver.mode "$mode"
    setprop crypto.ready 1
    exit 0
}

mapper_present() {
    [ -e "$1" ] || [ -b "$1" ]
}

mapper_size_bytes() {
    dev="$1"
    sz=""
    if command -v blockdev >/dev/null 2>&1; then
        sz=$(blockdev --getsize64 "$dev" 2>/dev/null)
    fi
    case "$sz" in
        ''|*[!0-9]*) ;;
        *)
            printf '%s\n' "$sz"
            return
            ;;
    esac

    base="${dev##*/}"
    sectors=""
    if [ -r "/sys/class/block/${base}/size" ]; then
        sectors=$(cat "/sys/class/block/${base}/size" 2>/dev/null)
    elif [ -L "$dev" ]; then
        link=$(readlink "$dev" 2>/dev/null)
        linkbase="${link##*/}"
        if [ -n "$linkbase" ] && [ -r "/sys/class/block/${linkbase}/size" ]; then
            sectors=$(cat "/sys/class/block/${linkbase}/size" 2>/dev/null)
        fi
    fi
    case "$sectors" in
        ''|*[!0-9]*)
            printf '%s\n' ""
            ;;
        *)
            # sysfs size is in 512-byte sectors; non-zero is enough for readiness.
            printf '%s\n' "$sectors"
            ;;
    esac
}

mapper_ready() {
    mapper_present "$1" || return 1
    sz=$(mapper_size_bytes "$1")
    case "$sz" in
        '')
            # Size unknown: existence is enough; mount decides later.
            return 0
            ;;
        0)
            return 1
            ;;
        *)
            return 0
            ;;
    esac
}

pair_ready() {
    suf="$1"
    mapper_ready "/dev/block/mapper/system${suf}" && \
        mapper_ready "/dev/block/mapper/vendor${suf}"
}

pair_zero_or_missing() {
    suf="$1"
    sys="/dev/block/mapper/system${suf}"
    ven="/dev/block/mapper/vendor${suf}"
    if mapper_present "$sys" && mapper_present "$ven"; then
        mapper_ready "$sys" && mapper_ready "$ven" && return 1
        return 0
    fi
    return 1
}

mapper_status() {
    name="$1"
    path="/dev/block/mapper/${name}"
    if ! mapper_present "$path"; then
        printf '%s\n' "missing"
        return
    fi
    sz=$(mapper_size_bytes "$path")
    case "$sz" in
        '') printf '%s\n' "present" ;;
        0) printf '%s\n' "zero" ;;
        *) printf '%s\n' "ready" ;;
    esac
}

log_mapper_scan() {
    log_msg "Mapper scan: system_a=$(mapper_status system_a) system_b=$(mapper_status system_b) system=$(mapper_status system) vendor_a=$(mapper_status vendor_a) vendor_b=$(mapper_status vendor_b) vendor=$(mapper_status vendor) odm_a=$(mapper_status odm_a) odm_b=$(mapper_status odm_b) odm=$(mapper_status odm)"
}

set_mapper_paths() {
    RESOLVED_SUFFIX="$1"
    SYSTEM_DEV="/dev/block/mapper/system${RESOLVED_SUFFIX}"
    VENDOR_DEV="/dev/block/mapper/vendor${RESOLVED_SUFFIX}"
    ODM_DEV="/dev/block/mapper/odm${RESOLVED_SUFFIX}"
}

# Candidate suffixes in preference order, skipping duplicates. Empty suffix is
# represented as "-" so the unsuffixed mapper names stay selectable.
build_suffix_candidates() {
    SLOT_SUFFIX="$1"
    OTHER_SUFFIX=$(other_slot "$SLOT_SUFFIX")
    CAND1="$SLOT_SUFFIX"
    CAND2="$OTHER_SUFFIX"
    CAND3=""
    if [ "$SLOT_SUFFIX" = "" ]; then
        CAND1=""
        CAND2="_a"
        CAND3="_b"
    elif [ "$OTHER_SUFFIX" = "" ]; then
        CAND2=""
        CAND3=""
    fi
}

suffix_token() {
    if [ -n "$1" ]; then
        printf '%s\n' "$1"
    else
        printf '%s\n' "-"
    fi
}

token_suffix() {
    if [ "$1" = "-" ]; then
        printf '%s\n' ""
    else
        printf '%s\n' "$1"
    fi
}

SLOT=$(normalize_slot "$(getprop ro.boot.slot_suffix)")
OTHER=$(other_slot "$SLOT")
build_suffix_candidates "$SLOT"
RESOLVED_SUFFIX=""
SYSTEM_DEV=""
VENDOR_DEV=""
ODM_DEV=""

# Prefer the active boot slot immediately when its logical pair is populated.
# If that pair is missing, keep waiting so a late-created active-slot mapper is
# not skipped in favour of the inactive slot. Once another populated pair is
# visible, wait a short settle window, then fall back. Zero-length active-slot
# devices can fall through immediately.
i=0
fallback_seen=0
while :; do
    if pair_ready "$SLOT"; then
        set_mapper_paths "$SLOT"
        break
    fi
    if pair_zero_or_missing "$SLOT"; then
        log_msg "Active slot mapper pair is zero-length (slot=$SLOT); checking other logical names"
        break
    fi
    if pair_ready "$OTHER" || pair_ready ""; then
        fallback_seen=1
    fi
    if [ "$SLOT" = "" ] && { pair_ready "_a" || pair_ready "_b"; }; then
        fallback_seen=1
    fi
    if [ "$fallback_seen" -eq 1 ] && [ $i -ge 10 ]; then
        log_msg "Active slot mapper pair unavailable (slot=$SLOT); falling back to other populated logical names"
        log_mapper_scan
        break
    fi
    if [ $i -ge 40 ]; then
        log_msg "Timed out waiting for active-slot mapper devices (slot=$SLOT)"
        log_mapper_scan
        break
    fi
    sleep 0.2
    i=$((i + 1))
done

mount_ro() {
    mount -t erofs -o ro "$1" "$2" 2>/dev/null || \
    mount -t ext4 -o ro "$1" "$2" 2>/dev/null || \
    mount -o ro "$1" "$2" 2>/dev/null
}

try_mount_suffix() {
    suf="$1"
    pair_ready "$suf" || return 1
    set_mapper_paths "$suf"
    umount "$TMP_MNT/system" 2>/dev/null
    umount "$TMP_MNT/vendor" 2>/dev/null
    umount "$TMP_MNT/odm" 2>/dev/null
    if mount_ro "$SYSTEM_DEV" "$TMP_MNT/system" && \
       mount_ro "$VENDOR_DEV" "$TMP_MNT/vendor"; then
        return 0
    fi
    log_msg "Read-only mount of $SYSTEM_DEV / $VENDOR_DEV failed (suffix=${suf:-none})"
    umount "$TMP_MNT/system" 2>/dev/null
    umount "$TMP_MNT/vendor" 2>/dev/null
    return 1
}

mkdir -p "$TMP_MNT/system" "$TMP_MNT/vendor" "$TMP_MNT/odm"

MOUNTED=0
TRIED_SUFFIXES=""
for token in "$(suffix_token "$CAND1")" "$(suffix_token "$CAND2")" "$(suffix_token "$CAND3")"; do
    suf=$(token_suffix "$token")
    # Skip duplicate candidates (e.g. OTHER empty on non-A/B).
    case " $TRIED_SUFFIXES " in
        *" $(suffix_token "$suf") "*) continue ;;
    esac
    TRIED_SUFFIXES="$TRIED_SUFFIXES $(suffix_token "$suf")"
    if try_mount_suffix "$suf"; then
        MOUNTED=1
        break
    fi
done

if [ "$MOUNTED" -ne 1 ]; then
    log_mapper_scan
    umount "$TMP_MNT/system" 2>/dev/null
    umount "$TMP_MNT/vendor" 2>/dev/null
    umount "$TMP_MNT/odm" 2>/dev/null
    rmdir "$TMP_MNT/system" "$TMP_MNT/vendor" "$TMP_MNT/odm" "$TMP_MNT" 2>/dev/null
    fallback_crypto "Unable to mount populated system/vendor logical partitions (boot slot=$SLOT)"
fi

if [ "$RESOLVED_SUFFIX" != "$SLOT" ]; then
    log_msg "Resolved logical mappers suffix=${RESOLVED_SUFFIX:-none} (boot slot=${SLOT:-none}): system=$SYSTEM_DEV vendor=$VENDOR_DEV odm=$ODM_DEV"
else
    log_msg "Mounted logical mappers suffix=${RESOLVED_SUFFIX:-none} (boot slot=${SLOT:-none}): system=$SYSTEM_DEV vendor=$VENDOR_DEV odm=$ODM_DEV"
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

log_msg "Synced boot_slot=$SLOT resolved_suffix=${RESOLVED_SUFFIX:-none} system=$SYSTEM_DEV vendor=$VENDOR_DEV odm=$ODM_DEV release=$RELEASE patch=$BUILD_PATCH vendor_patch=$VENDOR_PATCH first_api=$FIRST_API weaver=$WEAVER_MODE staged_tas=$STAGED_TAS"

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
