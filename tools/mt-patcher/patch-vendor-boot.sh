#!/system/bin/sh
# SPDX-License-Identifier: Apache-2.0
# YARP Recovery MT Manager Patcher for POCO X8 Pro / Redmi Turbo 5 (klee).
# Patches a stock vendor_boot.img (from this folder, or dumped from the active
# slot) into vendor_boot_YARP.img. Output only: nothing is ever written to a
# block device; flash the result yourself with fastboot.
#
# Usage in MT Manager: tap this file -> Execute (tick "Execute as root").
# Optional:
#   sh patch-vendor-boot.sh [stock_vendor_boot.img]
#   sh patch-vendor-boot.sh --slot current|inactive|a|b|both [stock_vendor_boot.img]
# Default dump source is the currently booted slot. --slot selects which
# installed vendor_boot to read when no image file is supplied. Output only.

WORK="/data/local/tmp/yarp-patcher"
FRAG_NAME="yarp-klee-recovery-fragment.cpio.lz4"
OUT_NAME="vendor_boot_YARP.img"

say() {
    printf '%s\n' "$*"
}

fail() {
    say ""
    say "ERROR: $*"
    say "FAILED - nothing was written to any partition."
    exit 1
}

# Locate the folder that contains this script (MT Manager passes its path as $0).
case "$0" in
    */*) SCRIPT_DIR="${0%/*}" ;;
    *)   SCRIPT_DIR="." ;;
esac
SCRIPT_DIR="$(cd "$SCRIPT_DIR" 2>/dev/null && pwd)"
if [ -z "$SCRIPT_DIR" ] || [ ! -f "$SCRIPT_DIR/$FRAG_NAME" ]; then
    if [ -f "./$FRAG_NAME" ]; then
        SCRIPT_DIR="$(pwd)"
    fi
fi

say "========================================================="
say "  YARP Recovery MT Patcher - POCO X8 Pro / Turbo 5 (klee)"
say "========================================================="
say ""

# Root is needed to read the vendor_boot partition and to run the binary
# from /data/local/tmp (shared storage is mounted noexec).
if [ "$(id -u 2>/dev/null)" != "0" ]; then
    fail "Root access is required. In MT Manager tap patch-vendor-boot.sh, choose Execute and tick 'Execute as root' (the phone must be rooted)."
fi

ARCH="$(uname -m 2>/dev/null)"
[ "$ARCH" = "aarch64" ] || fail "Unsupported architecture: ${ARCH:-unknown} (expected aarch64)."

BIN_SRC="$SCRIPT_DIR/bin/yarp_vb_repack"
FRAG="$SCRIPT_DIR/$FRAG_NAME"
[ -s "$BIN_SRC" ] || fail "Missing $BIN_SRC. Extract the whole ZIP into one folder first."
[ -s "$FRAG" ] || fail "Missing $FRAG. Extract the whole ZIP into one folder first."

normalize_slot() {
    case "$1" in
        _a|_b) printf '%s\n' "$1" ;;
        a|b|A|B) printf '_%s\n' "$(printf '%s' "$1" | tr 'AB' 'ab')" ;;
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
                androidboot.slot_suffix=*) slot="$(normalize_slot "${tok#androidboot.slot_suffix=}")" ;;
                androidboot.slot=*) slot="$(normalize_slot "${tok#androidboot.slot=}")" ;;
            esac
        done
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
        if [ -n "$slot" ] && [ -e "$dir/vendor_boot${slot}" ]; then
            printf '%s\n' "$dir/vendor_boot${slot}"
            return 0
        fi
    done
    if [ -z "$slot" ]; then
        for cand in /dev/block/by-name/vendor_boot /dev/block/by-name/vendor_boot_a /dev/block/by-name/vendor_boot_b; do
            [ -e "$cand" ] && { printf '%s\n' "$cand"; return 0; }
        done
    fi
    return 1
}

# Pick the input image and optional target slot.
SLOT_SEL="current"
INPUT=""
if [ "${1:-}" = "--slot" ]; then
    SLOT_SEL="${2:-}"
    INPUT="${3:-}"
    case "$SLOT_SEL" in
        current|inactive|a|b|A|B|_a|_b|both) ;;
        *) fail "Unknown --slot value '$SLOT_SEL' (use current, inactive, a, b, or both)" ;;
    esac
elif [ -n "${1:-}" ]; then
    INPUT="$1"
fi

DUMPED=0
if [ -n "$INPUT" ]; then
    [ -f "$INPUT" ] || fail "File not found: $INPUT"
    INPUT_DESC="$INPUT"
    [ "$SLOT_SEL" = "both" ] && fail "--slot both dumps installed partitions; do not combine it with an input image"
elif [ -f "$SCRIPT_DIR/vendor_boot.img" ] && [ "$SLOT_SEL" = "current" ]; then
    INPUT="$SCRIPT_DIR/vendor_boot.img"
    INPUT_DESC="$INPUT"
fi

rm -rf "$WORK"
mkdir -p "$WORK" || fail "Cannot create $WORK"
cp -f "$BIN_SRC" "$WORK/yarp_vb_repack" || fail "Cannot copy the patcher binary to $WORK"
chmod 0755 "$WORK/yarp_vb_repack"
REPACK="$WORK/yarp_vb_repack"

dump_slot() {
    slot="$1"
    dest="$2"
    dev="$(find_vb "$slot")" || fail "Cannot find vendor_boot${slot} block device"
    say "Dumping $dev (slot ${slot:-unknown})"
    dd if="$dev" of="$dest" bs=1048576 2>/dev/null || fail "Cannot read $dev"
}

if [ -z "$INPUT" ]; then
    BOOT_SLOT="$(boot_slot)"
    case "$SLOT_SEL" in
        current) SLOT="$BOOT_SLOT" ;;
        inactive) SLOT="$(other_slot "$BOOT_SLOT")" ;;
        both) SLOT="both" ;;
        *) SLOT="$(normalize_slot "$SLOT_SEL")" ;;
    esac
    [ -n "$SLOT" ] || fail "Could not determine which slot to dump (booted slot=${BOOT_SLOT:-unknown})"
    say "No vendor_boot.img selected; dumping the installed image."
    say "Booted slot : ${BOOT_SLOT:-unknown}"
    say "Target slot : $SLOT"
    if [ "$SLOT" = "both" ]; then
        dump_slot "_a" "$WORK/vendor_boot_stock_a.img"
        dump_slot "_b" "$WORK/vendor_boot_stock_b.img"
        DUMPED=1
        INPUT="$WORK/vendor_boot_stock_a.img"
        INPUT_DESC="vendor_boot_a and vendor_boot_b"
    else
        INPUT="$WORK/vendor_boot_stock.img"
        dump_slot "$SLOT" "$INPUT"
        DUMPED=1
        INPUT_DESC="vendor_boot${SLOT} (installed vendor_boot)"
        if cp -f "$INPUT" "$SCRIPT_DIR/vendor_boot_stock_backup${SLOT}.img" 2>/dev/null; then
            BACKUP="$SCRIPT_DIR/vendor_boot_stock_backup${SLOT}.img"
        fi
    fi
fi

check_vndrboot() {
    img="$1"
    desc="$2"
    [ -s "$img" ] || fail "Input image is empty: $desc"
    magic="$(dd if="$img" bs=8 count=1 2>/dev/null)"
    if [ "$magic" != "VNDRBOOT" ]; then
        if [ "$DUMPED" = "1" ]; then
            fail "$desc does not contain a vendor_boot image (no VNDRBOOT header)."
        fi
        fail "$desc is not a vendor_boot image (no VNDRBOOT header). If it is a sparse image, convert it to raw first."
    fi
}

sha_of() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | cut -d ' ' -f 1
    elif [ -x /system/bin/toybox ]; then
        /system/bin/toybox sha256sum "$1" | cut -d ' ' -f 1
    else
        printf '%s\n' "(sha256sum not available)"
    fi
}

patch_one() {
    src="$1"
    dest="$2"
    tmp="$WORK/$(basename "$dest").tmp"
    if ! "$REPACK" "$src" "$FRAG" "$tmp"; then
        rm -f "$tmp"
        fail "Patching failed for $src. The input image was not modified."
    fi
    [ -s "$tmp" ] || fail "Patcher produced no output for $src"
    cp -f "$tmp" "$dest" || fail "Cannot write $dest"
    chmod 0644 "$dest" 2>/dev/null
}

# Output goes next to the script; fall back to /sdcard/Download/YARP.
OUT_DIR="$SCRIPT_DIR"
if ! ( : > "$OUT_DIR/.yarp_write_test" ) 2>/dev/null; then
    OUT_DIR="/sdcard/Download/YARP"
    mkdir -p "$OUT_DIR" || fail "Cannot write to $SCRIPT_DIR or $OUT_DIR"
fi
rm -f "$OUT_DIR/.yarp_write_test"

if [ "${SLOT:-}" = "both" ]; then
    check_vndrboot "$WORK/vendor_boot_stock_a.img" "vendor_boot_a"
    check_vndrboot "$WORK/vendor_boot_stock_b.img" "vendor_boot_b"
    OUT_A="$OUT_DIR/vendor_boot_YARP_a.img"
    OUT_B="$OUT_DIR/vendor_boot_YARP_b.img"
    rm -f "$OUT_A" "$OUT_B"
    say "Input  : vendor_boot_a and vendor_boot_b"
    say "Output : $OUT_A"
    say "         $OUT_B"
    say ""
    patch_one "$WORK/vendor_boot_stock_a.img" "$OUT_A"
    patch_one "$WORK/vendor_boot_stock_b.img" "$OUT_B"
    rm -rf "$WORK"
    say ""
    say "========================================================="
    say "  SUCCESS! Output only - nothing was flashed."
    say "  Slot _a : $OUT_A"
    say "            SHA256 $(sha_of "$OUT_A")"
    say "  Slot _b : $OUT_B"
    say "            SHA256 $(sha_of "$OUT_B")"
    say ""
    say "  Flash each slot yourself via Fastboot:"
    say "    fastboot flash vendor_boot_a vendor_boot_YARP_a.img"
    say "    fastboot flash vendor_boot_b vendor_boot_YARP_b.img"
    say "    fastboot reboot recovery"
    say "========================================================="
    exit 0
fi

check_vndrboot "$INPUT" "$INPUT_DESC"

OUTPUT="$OUT_DIR/$OUT_NAME"
rm -f "$OUTPUT"

say "Input  : $INPUT_DESC"
say "Output : $OUTPUT"
say ""

patch_one "$INPUT" "$OUTPUT"
SUM="$(sha_of "$OUTPUT")"
SIZE="$(wc -c < "$OUTPUT" | tr -dc '0-9')"

rm -rf "$WORK"

say ""
say "========================================================="
say "  SUCCESS! Output only - nothing was flashed."
say ""
say "  File   : $OUTPUT"
say "  Size   : $SIZE bytes"
say "  SHA256 : $SUM"
if [ -n "${BACKUP:-}" ]; then
    say "  Backup : $BACKUP (installed vendor_boot before patching)"
fi
say ""
say "  Flash it yourself via Fastboot:"
say "    fastboot flash vendor_boot $OUT_NAME"
say "    fastboot reboot recovery"
say "========================================================="
exit 0
