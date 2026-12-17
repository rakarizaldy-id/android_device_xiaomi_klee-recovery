#!/usr/bin/env bash
# Packs the final dual-fragment vendor_boot v4 image for POCO X8 Pro (klee):
#   Fragment 0 (PLATFORM): clean stock modules + fstab.mt6899 (16.30 MiB LZ4-HC)
#   Fragment 1 (RECOVERY): freshly compiled YARP twrp-16.0 recovery ramdisk
# No UPX packing, no library deletion hacks, strictly verified <= 64 MiB.
set -euo pipefail

DEVICE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
TOP_DIR="$(cd -- "${DEVICE_DIR}/../../.." && pwd -P)"
PRODUCT_OUT="${1:-${OUT_DIR:-${TOP_DIR}/out}/target/product/klee}"
OUTPUT_IMAGE="${2:-${PRODUCT_OUT}/yarp-klee-vendor_boot.img}"

HOST_BIN="${PRODUCT_OUT%/target/product/klee}/host/linux-x86/bin"
MKBOOTIMG="${HOST_BIN}/mkbootimg"
AVBTOOL="${HOST_BIN}/avbtool"
LZ4_BIN="$(command -v lz4 || echo "${HOST_BIN}/lz4")"

STOCK_DTB="${DEVICE_DIR}/prebuilt/dtb/mt6899-klee.dtb"
PLATFORM_LZ4="${DEVICE_DIR}/prebuilt/vendor_ramdisk_platform.cpio.lz4"
VENDOR_BOOT_PARTITION_SIZE=67108864

# Locate the built recovery ramdisk fragment from AOSP/YARP output
RECOVERY_SRC=""
for candidate in \
    "${PRODUCT_OUT}/obj/PACKAGING/vendor_ramdisk_fragments_intermediates/recovery.cpio.lz4" \
    "${PRODUCT_OUT}/ramdisk-recovery.img"; do
    if [[ -s "$candidate" ]]; then
        RECOVERY_SRC="$candidate"
        break
    fi
done

if [[ -z "$RECOVERY_SRC" ]]; then
    echo "ERROR: Could not locate built recovery ramdisk in ${PRODUCT_OUT}" >&2
    exit 1
fi

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/yarp-klee-vb.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT

# Ensure PLATFORM fstab is AVB-free and includes AVB-free mi_product entries before mi_ext
PLATFORM_CPIO="${work_dir}/platform.cpio"
PLATFORM_CLEAN_CPIO="${work_dir}/platform_clean.cpio"
PLATFORM_FINAL_LZ4="${work_dir}/platform_final.cpio.lz4"
"$LZ4_BIN" -d -f "$PLATFORM_LZ4" "$PLATFORM_CPIO"
python3 - "$PLATFORM_CPIO" "$PLATFORM_CLEAN_CPIO" "${DEVICE_DIR}/tools/inject-into-stock-vendor-boot.py" <<'PY'
import importlib.util, pathlib, sys
in_cpio, out_cpio, helper_py = sys.argv[1], sys.argv[2], sys.argv[3]
spec = importlib.util.spec_from_file_location("vb_helper", helper_py)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
pathlib.Path(out_cpio).write_bytes(mod.filter_platform_cpio(pathlib.Path(in_cpio).read_bytes()))
PY
"$LZ4_BIN" -l -12 -f "$PLATFORM_CLEAN_CPIO" "$PLATFORM_FINAL_LZ4"

# Recompress recovery fragment losslessly with LZ4 legacy HC (-l -12) for optimal headroom
RECOVERY_CPIO="${work_dir}/recovery.cpio"
RECOVERY_LZ4="${work_dir}/recovery.cpio.lz4"
magic4="$(xxd -p -l 4 "$RECOVERY_SRC")"
magic2="$(xxd -p -l 2 "$RECOVERY_SRC")"
if [[ "$magic4" == "02214c18" || "$magic4" == "04224d18" ]]; then
    "$LZ4_BIN" -d -f "$RECOVERY_SRC" "$RECOVERY_CPIO"
    "$LZ4_BIN" -l -12 -f "$RECOVERY_CPIO" "$RECOVERY_LZ4"
elif [[ "$magic2" == "1f8b" ]]; then
    gzip -dc "$RECOVERY_SRC" > "$RECOVERY_CPIO"
    "$LZ4_BIN" -l -12 -f "$RECOVERY_CPIO" "$RECOVERY_LZ4"
else
    cp -f "$RECOVERY_SRC" "$RECOVERY_LZ4"
fi

plat_bytes=$(stat -c '%s' "$PLATFORM_FINAL_LZ4")
rec_bytes=$(stat -c '%s' "$RECOVERY_LZ4")
dtb_bytes=$(stat -c '%s' "$STOCK_DTB")
echo "=== vendor_boot v4 size budget ==="
printf "  PLATFORM ramdisk : %8.2f MiB (%d bytes)\n" "$(awk "BEGIN{print $plat_bytes/1048576}")" "$plat_bytes"
printf "  RECOVERY ramdisk : %8.2f MiB (%d bytes)\n" "$(awk "BEGIN{print $rec_bytes/1048576}")" "$rec_bytes"
printf "  Stock DTB        : %8.2f MiB (%d bytes)\n" "$(awk "BEGIN{print $dtb_bytes/1048576}")" "$dtb_bytes"
printf "  Total payload    : %8.2f MiB / 64.00 MiB\n" "$(awk "BEGIN{print ($plat_bytes+$rec_bytes+$dtb_bytes)/1048576}")"

unsigned_img="${work_dir}/vendor_boot.img"
"$MKBOOTIMG" \
    --dtb "$STOCK_DTB" \
    --base 0x3fff8000 \
    --pagesize 4096 \
    --vendor_cmdline "bootopt=64S3,32N2,64N2 erofs.reserved_pages=64" \
    --header_version 4 \
    --kernel_offset 0x00008000 \
    --ramdisk_offset 0x26f08000 \
    --tags_offset 0x07c88000 \
    --dtb_offset 0x07c88000 \
    --ramdisk_type platform \
    --ramdisk_name "" \
    --vendor_ramdisk_fragment "$PLATFORM_FINAL_LZ4" \
    --ramdisk_type recovery \
    --ramdisk_name recovery \
    --vendor_ramdisk_fragment "$RECOVERY_LZ4" \
    --vendor_boot "$unsigned_img"

fp="$(cat "${PRODUCT_OUT}/build_fingerprint.txt" 2>/dev/null || echo "POCO/klee_global/klee:16/BP2A.250605.031.A3/yarp:userdebug/test-keys")"
"$AVBTOOL" add_hash_footer \
    --image "$unsigned_img" \
    --partition_size "$VENDOR_BOOT_PARTITION_SIZE" \
    --partition_name vendor_boot \
    --prop "com.android.build.vendor_boot.fingerprint:${fp}"

mkdir -p "$(dirname "$OUTPUT_IMAGE")"
cp -f "$unsigned_img" "$OUTPUT_IMAGE"
cp -f "$RECOVERY_LZ4" "$(dirname "$OUTPUT_IMAGE")/yarp-klee-recovery-fragment.cpio.lz4"
echo "Successfully built: $OUTPUT_IMAGE ($(stat -c '%s' "$OUTPUT_IMAGE") bytes)"
