#!/usr/bin/env bash
# Builds and self-tests yarp_vb_repack (host x86_64 + static ARM64), then packages
# the flashable Universal YARP Recovery Installer ZIP for POCO X8 Pro (klee).
set -euo pipefail

DEVICE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
TOP_DIR="$(cd -- "${DEVICE_DIR}/../../.." && pwd -P)"
PRODUCT_OUT="${1:-${OUT_DIR:-${TOP_DIR}/out}/target/product/klee}"
RECOVERY_FRAG="${2:?Usage: $0 <product_out> <recovery.cpio.lz4> <output.zip>}"
OUTPUT_ZIP="${3:?Usage: $0 <product_out> <recovery.cpio.lz4> <output.zip>}"
TEST_VENDOR_BOOT="${4:-}"

LZ4_SRC="${TOP_DIR}/external/lz4/lib"
REPACK_SRC="${DEVICE_DIR}/tools/yarp_vb_repack/yarp_vb_repack.c"
HOST_BIN="${PRODUCT_OUT%/target/product/klee}/host/linux-x86/bin"
AVBTOOL="${HOST_BIN}/avbtool"

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/yarp-klee-zip.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT

LZ4_FILES=(
    "${LZ4_SRC}/lz4.c"
    "${LZ4_SRC}/lz4hc.c"
    "${LZ4_SRC}/lz4frame.c"
    "${LZ4_SRC}/xxhash.c"
)

echo "=== Compiling yarp_vb_repack (host x86_64 self-test) ==="
gcc -O2 -Wall -Wextra -Werror -I"${LZ4_SRC}" -c "${REPACK_SRC}" -o "${work_dir}/repack_host.o"
host_objs=("${work_dir}/repack_host.o")
for f in "${LZ4_FILES[@]}"; do
    obj="${work_dir}/host_$(basename "$f" .c).o"
    gcc -O2 -w -I"${LZ4_SRC}" -c "$f" -o "$obj"
    host_objs+=("$obj")
done
gcc -O2 "${host_objs[@]}" -o "${work_dir}/yarp_vb_repack_host"

if [[ -n "$TEST_VENDOR_BOOT" && -s "$TEST_VENDOR_BOOT" ]]; then
    echo "=== Running host self-test on ${TEST_VENDOR_BOOT} ==="
    "${work_dir}/yarp_vb_repack_host" \
        "$TEST_VENDOR_BOOT" \
        "$RECOVERY_FRAG" \
        "${work_dir}/vendor_boot.img"
    if [[ -x "$AVBTOOL" ]]; then
        echo "=== Verifying AVB hash footer via avbtool info_image & verify_image ==="
        "$AVBTOOL" info_image --image "${work_dir}/vendor_boot.img"
        "$AVBTOOL" verify_image --image "${work_dir}/vendor_boot.img"
    fi
fi

echo "=== Compiling yarp_vb_repack (static aarch64 for on-device ZIP) ==="
aarch64-linux-gnu-gcc -O2 -Wall -Wextra -Werror -I"${LZ4_SRC}" -c "${REPACK_SRC}" -o "${work_dir}/repack_arm64.o"
arm64_objs=("${work_dir}/repack_arm64.o")
for f in "${LZ4_FILES[@]}"; do
    obj="${work_dir}/arm64_$(basename "$f" .c).o"
    aarch64-linux-gnu-gcc -O2 -w -I"${LZ4_SRC}" -c "$f" -o "$obj"
    arm64_objs+=("$obj")
done
aarch64-linux-gnu-gcc -O2 -static -s "${arm64_objs[@]}" -o "${work_dir}/yarp_vb_repack_arm64"
arch_info="$(file "${work_dir}/yarp_vb_repack_arm64")"
echo "$arch_info"
echo "$arch_info" | grep -q 'ARM aarch64'
echo "$arch_info" | grep -q 'statically linked'

echo "=== Packaging universal flashable installer ZIP ==="
stage="${work_dir}/stage"
mkdir -p "${stage}/META-INF/com/google/android" "${stage}/bin"
cp -f "${DEVICE_DIR}/tools/installer/update-binary" "${stage}/META-INF/com/google/android/update-binary"
cp -f "${DEVICE_DIR}/tools/installer/updater-script" "${stage}/META-INF/com/google/android/updater-script"
chmod 0755 "${stage}/META-INF/com/google/android/update-binary"
cp -f "${work_dir}/yarp_vb_repack_arm64" "${stage}/bin/yarp_vb_repack"
chmod 0755 "${stage}/bin/yarp_vb_repack"
cp -f "${RECOVERY_FRAG}" "${stage}/yarp-klee-recovery-fragment.cpio.lz4"

mkdir -p "$(dirname "$OUTPUT_ZIP")"
rm -f "$OUTPUT_ZIP"
# Store the already-compressed LZ4 fragment without re-deflating (-n .lz4) for faster flashing
(cd "$stage" && zip -r9 -n .lz4 "$OUTPUT_ZIP" META-INF bin yarp-klee-recovery-fragment.cpio.lz4)
echo "Successfully built universal installer: ${OUTPUT_ZIP} ($(stat -c '%s' "$OUTPUT_ZIP") bytes)"
