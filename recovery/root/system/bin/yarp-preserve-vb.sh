#!/system/bin/sh
# SPDX-License-Identifier: Apache-2.0
# After a successful A/B payload install, repack the target slot's newly written
# vendor_boot so YARP stays installed. The new ROM's PLATFORM ramdisk and DTB
# are preserved; only the YARP RECOVERY fragment is injected.

export PATH="/system/bin:/sbin:/vendor/bin:$PATH"

say() {
    printf '%s\n' "$*"
}

find_repack() {
    for cand in /system/bin/yarp_vb_repack /sbin/yarp_vb_repack; do
        [ -x "$cand" ] && { printf '%s\n' "$cand"; return 0; }
    done
    return 1
}

normalize_slot() {
    case "$1" in
        _a|_b) printf '%s\n' "$1" ;;
        a|b) printf '_%s\n' "$1" ;;
        *) printf '%s\n' "" ;;
    esac
}

other_slot() {
    case "$1" in
        _a) printf '%s\n' "_b" ;;
        _b) printf '%s\n' "_a" ;;
        *) printf '%s\n' "" ;;
    esac
}

boot_slot() {
    slot="$(normalize_slot "$(getprop ro.boot.slot_suffix 2>/dev/null)")"
    if [ -z "$slot" ]; then
        for tok in $(cat /proc/cmdline 2>/dev/null); do
            case "$tok" in
                androidboot.slot_suffix=*)
                    slot="$(normalize_slot "${tok#androidboot.slot_suffix=}")"
                    ;;
                androidboot.slot=*)
                    slot="$(normalize_slot "${tok#androidboot.slot=}")"
                    ;;
            esac
        done
    fi
    if [ -z "$slot" ] && command -v bootctl >/dev/null 2>&1; then
        case "$(bootctl get-current-slot 2>/dev/null)" in
            0) slot="_a" ;;
            1) slot="_b" ;;
        esac
    fi
    printf '%s\n' "$slot"
}

find_vb() {
    slot="$1"
    for dir in \
        /dev/block/by-name \
        /dev/block/bootdevice/by-name \
        /dev/block/platform/bootdevice/by-name \
        /dev/block/platform/soc/112b0000.ufshci/by-name
    do
        if [ -e "$dir/vendor_boot${slot}" ]; then
            printf '%s\n' "$dir/vendor_boot${slot}"
            return 0
        fi
    done
    return 1
}

MODE="${1:---target-inactive}"
CURRENT="$(boot_slot)"
TARGET=""
case "$MODE" in
    --target-inactive)
        TARGET="$(other_slot "$CURRENT")"
        ;;
    --slot)
        TARGET="$(normalize_slot "$2")"
        ;;
    *)
        say "Usage: yarp-preserve-vb.sh [--target-inactive|--slot _a|_b]"
        exit 2
        ;;
esac

if [ -z "$CURRENT" ] || [ -z "$TARGET" ]; then
    say "YARP auto-patch failed: could not determine boot/target slot (boot=${CURRENT:-unknown})"
    exit 1
fi

REPACK="$(find_repack)" || {
    say "YARP auto-patch failed: yarp_vb_repack is not available in recovery"
    exit 1
}

SRC_DEV="$(find_vb "$CURRENT")" || {
    say "YARP auto-patch failed: current vendor_boot${CURRENT} not found"
    exit 1
}
DST_DEV="$(find_vb "$TARGET")" || {
    say "YARP auto-patch failed: target vendor_boot${TARGET} not found"
    exit 1
}

SRC_REAL="$(readlink -f "$SRC_DEV" 2>/dev/null || printf '%s\n' "$SRC_DEV")"
DST_REAL="$(readlink -f "$DST_DEV" 2>/dev/null || printf '%s\n' "$DST_DEV")"
if [ "$SRC_REAL" = "$DST_REAL" ]; then
    say "YARP auto-patch failed: vendor_boot${CURRENT} and vendor_boot${TARGET} resolve to the same device"
    exit 1
fi

WORK="/tmp/yarp-preserve-vb"
rm -rf "$WORK"
mkdir -p "$WORK" || {
    say "YARP auto-patch failed: cannot create $WORK"
    exit 1
}

FRAG="$WORK/recovery.cpio.lz4"
IN_IMG="$WORK/target.img"
OUT_IMG="$WORK/target-yarp.img"

say "YARP: preserving recovery on target slot ${TARGET} (booted ${CURRENT})"
if ! dd if="$SRC_DEV" of="$WORK/current.img" bs=1048576 2>/dev/null; then
    say "YARP auto-patch failed: cannot read $SRC_DEV"
    rm -rf "$WORK"
    exit 1
fi
if ! "$REPACK" --extract-recovery "$WORK/current.img" "$FRAG"; then
    say "YARP auto-patch failed: current slot ${CURRENT} has no YARP recovery fragment"
    rm -rf "$WORK"
    exit 1
fi
if ! dd if="$DST_DEV" of="$IN_IMG" bs=1048576 2>/dev/null; then
    say "YARP auto-patch failed: cannot read $DST_DEV"
    rm -rf "$WORK"
    exit 1
fi

MAGIC="$(dd if="$IN_IMG" bs=8 count=1 2>/dev/null)"
if [ "$MAGIC" != "VNDRBOOT" ]; then
    say "YARP auto-patch failed: target slot ${TARGET} vendor_boot has no VNDRBOOT header"
    rm -rf "$WORK"
    exit 1
fi

if ! "$REPACK" "$IN_IMG" "$FRAG" "$OUT_IMG"; then
    say "YARP auto-patch failed: repack of vendor_boot${TARGET} failed (partition untouched)"
    rm -rf "$WORK"
    exit 1
fi

IN_SZ="$(wc -c < "$IN_IMG" | tr -dc '0-9')"
OUT_SZ="$(wc -c < "$OUT_IMG" | tr -dc '0-9')"
if [ -z "$OUT_SZ" ] || [ "$OUT_SZ" != "$IN_SZ" ]; then
    say "YARP auto-patch failed: size mismatch on vendor_boot${TARGET} (in=$IN_SZ out=$OUT_SZ)"
    rm -rf "$WORK"
    exit 1
fi

if ! dd if="$OUT_IMG" of="$DST_DEV" bs=1048576 2>/dev/null; then
    say "YARP auto-patch failed: cannot write $DST_DEV"
    rm -rf "$WORK"
    exit 1
fi
sync

rm -rf "$WORK"
say "YARP auto-patched to slot ${TARGET}"
exit 0
