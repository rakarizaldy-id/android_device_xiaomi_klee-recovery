#!/system/bin/sh
# SPDX-License-Identifier: Apache-2.0
# YARP Recovery MT Manager Patcher for POCO X8 Pro / Redmi Turbo 5 (klee).
# Patches a stock vendor_boot.img (from this folder, or dumped from the active
# slot) into vendor_boot_YARP.img. Output only: nothing is ever written to a
# block device; flash the result yourself with fastboot.
#
# Usage in MT Manager: tap this file -> Execute (tick "Execute as root").
# Optional: sh patch-vendor-boot.sh [stock_vendor_boot.img]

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

# Pick the input image.
INPUT="${1:-}"
DUMPED=0
if [ -n "$INPUT" ]; then
    [ -f "$INPUT" ] || fail "File not found: $INPUT"
    INPUT_DESC="$INPUT"
elif [ -f "$SCRIPT_DIR/vendor_boot.img" ]; then
    INPUT="$SCRIPT_DIR/vendor_boot.img"
    INPUT_DESC="$INPUT"
fi

rm -rf "$WORK"
mkdir -p "$WORK" || fail "Cannot create $WORK"
cp -f "$BIN_SRC" "$WORK/yarp_vb_repack" || fail "Cannot copy the patcher binary to $WORK"
chmod 0755 "$WORK/yarp_vb_repack"
REPACK="$WORK/yarp_vb_repack"

if [ -z "$INPUT" ]; then
    SLOT="$(getprop ro.boot.slot_suffix 2>/dev/null)"
    DEV="/dev/block/by-name/vendor_boot${SLOT}"
    if [ ! -e "$DEV" ]; then
        for cand in /dev/block/by-name/vendor_boot /dev/block/by-name/vendor_boot_a /dev/block/by-name/vendor_boot_b; do
            if [ -e "$cand" ]; then
                DEV="$cand"
                break
            fi
        done
    fi
    [ -e "$DEV" ] || fail "No vendor_boot.img in $SCRIPT_DIR and no vendor_boot partition found. Put the stock vendor_boot.img from your ROM into this folder and run again."
    say "No vendor_boot.img in this folder; dumping the installed one."
    say "Active slot : ${SLOT:-none}"
    INPUT="$WORK/vendor_boot_stock.img"
    dd if="$DEV" of="$INPUT" bs=1048576 2>/dev/null || fail "Cannot read $DEV"
    DUMPED=1
    INPUT_DESC="$DEV (installed vendor_boot)"
    # Keep a copy of the dumped stock image next to the script for rollback.
    if cp -f "$INPUT" "$SCRIPT_DIR/vendor_boot_stock_backup.img" 2>/dev/null; then
        BACKUP="$SCRIPT_DIR/vendor_boot_stock_backup.img"
    fi
fi

[ -s "$INPUT" ] || fail "Input image is empty: $INPUT_DESC"
MAGIC="$(dd if="$INPUT" bs=8 count=1 2>/dev/null)"
if [ "$MAGIC" != "VNDRBOOT" ]; then
    if [ "$DUMPED" = "1" ]; then
        fail "$DEV does not contain a vendor_boot image (no VNDRBOOT header)."
    fi
    fail "$INPUT_DESC is not a vendor_boot image (no VNDRBOOT header). If it is a sparse image, convert it to raw first."
fi

# Output goes next to the script; fall back to /sdcard/Download/YARP.
OUT_DIR="$SCRIPT_DIR"
if ! ( : > "$OUT_DIR/.yarp_write_test" ) 2>/dev/null; then
    OUT_DIR="/sdcard/Download/YARP"
    mkdir -p "$OUT_DIR" || fail "Cannot write to $SCRIPT_DIR or $OUT_DIR"
fi
rm -f "$OUT_DIR/.yarp_write_test"
OUTPUT="$OUT_DIR/$OUT_NAME"
rm -f "$OUTPUT"

say "Input  : $INPUT_DESC"
say "Output : $OUTPUT"
say ""

TMP_OUT="$WORK/$OUT_NAME"
if ! "$REPACK" "$INPUT" "$FRAG" "$TMP_OUT"; then
    rm -f "$TMP_OUT"
    fail "Patching failed. The input image was not modified."
fi
[ -s "$TMP_OUT" ] || fail "Patcher produced no output."

cp -f "$TMP_OUT" "$OUTPUT" || fail "Cannot write $OUTPUT"
chmod 0644 "$OUTPUT" 2>/dev/null

if command -v sha256sum >/dev/null 2>&1; then
    SUM="$(sha256sum "$OUTPUT" | cut -d ' ' -f 1)"
elif [ -x /system/bin/toybox ]; then
    SUM="$(/system/bin/toybox sha256sum "$OUTPUT" | cut -d ' ' -f 1)"
else
    SUM="(sha256sum not available)"
fi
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
