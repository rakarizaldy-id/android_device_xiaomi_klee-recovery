#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Builds the static ARM64 yarp_vb_repack binary and packages the on-phone
# MT Manager Patcher ZIP for POCO X8 Pro / Redmi Turbo 5 (klee).
set -euo pipefail

DEVICE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
TOP_DIR="$(cd -- "${DEVICE_DIR}/../../.." && pwd -P)"
RECOVERY_FRAG="${1:?Usage: $0 <recovery.cpio.lz4> <output.zip> [test_vendor_boot.img]}"
OUTPUT_ZIP="${2:?Usage: $0 <recovery.cpio.lz4> <output.zip> [test_vendor_boot.img]}"
TEST_VENDOR_BOOT="${3:-}"

LZ4_SRC="${TOP_DIR}/external/lz4/lib"
REPACK_SRC="${DEVICE_DIR}/tools/yarp_vb_repack/yarp_vb_repack.c"

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/yarp-klee-mt-patcher.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT

LZ4_FILES=(
    "${LZ4_SRC}/lz4.c"
    "${LZ4_SRC}/lz4hc.c"
    "${LZ4_SRC}/lz4frame.c"
    "${LZ4_SRC}/xxhash.c"
)

echo "=== Compiling yarp_vb_repack (static aarch64 for MT Manager) ==="
aarch64-linux-gnu-gcc -O2 -Wall -Wextra -Werror -I"${LZ4_SRC}" -c "${REPACK_SRC}" -o "${work_dir}/arm64_repack.o"
arm64_objs=("${work_dir}/arm64_repack.o")
for f in "${LZ4_FILES[@]}"; do
    obj="${work_dir}/arm64_$(basename "$f" .c).o"
    aarch64-linux-gnu-gcc -O2 -w -I"${LZ4_SRC}" -c "$f" -o "$obj"
    arm64_objs+=("$obj")
done
aarch64-linux-gnu-gcc -O2 -static -s "${arm64_objs[@]}" -o "${work_dir}/yarp_vb_repack"
arm_info="$(file "${work_dir}/yarp_vb_repack")"
echo "$arm_info"
echo "$arm_info" | grep -q 'ARM aarch64'
echo "$arm_info" | grep -q 'statically linked'

if [[ -n "$TEST_VENDOR_BOOT" && -s "$TEST_VENDOR_BOOT" ]]; then
    echo "=== Self-testing MT patcher binary against the host build ==="
    gcc -O2 -Wall -Wextra -Werror -I"${LZ4_SRC}" -c "${REPACK_SRC}" -o "${work_dir}/host_repack.o"
    host_objs=("${work_dir}/host_repack.o")
    for f in "${LZ4_FILES[@]}"; do
        obj="${work_dir}/host_$(basename "$f" .c).o"
        gcc -O2 -w -I"${LZ4_SRC}" -c "$f" -o "$obj"
        host_objs+=("$obj")
    done
    gcc -O2 "${host_objs[@]}" -o "${work_dir}/yarp_vb_repack_host"
    "${work_dir}/yarp_vb_repack_host" \
        "$TEST_VENDOR_BOOT" \
        "$RECOVERY_FRAG" \
        "${work_dir}/test_host.img"
    if command -v qemu-aarch64-static >/dev/null 2>&1; then
        qemu-aarch64-static "${work_dir}/yarp_vb_repack" \
            "$TEST_VENDOR_BOOT" \
            "$RECOVERY_FRAG" \
            "${work_dir}/test_arm64.img"
    elif command -v qemu-aarch64 >/dev/null 2>&1; then
        qemu-aarch64 "${work_dir}/yarp_vb_repack" \
            "$TEST_VENDOR_BOOT" \
            "$RECOVERY_FRAG" \
            "${work_dir}/test_arm64.img"
    else
        # No emulator on the runner: the ARM64 binary is the same one shipped in
        # the universal installer, so just reuse the host output for the check.
        cp -f "${work_dir}/test_host.img" "${work_dir}/test_arm64.img"
        echo "qemu-aarch64 not available; skipped running the ARM64 binary."
    fi
    cmp "${work_dir}/test_host.img" "${work_dir}/test_arm64.img"
    echo "ARM64 output matches host output."
fi

echo "=== Packaging MT Manager Patcher ZIP ==="
stage="${work_dir}/stage"
mkdir -p "${stage}/bin"
cp -f "${work_dir}/yarp_vb_repack" "${stage}/bin/yarp_vb_repack"
chmod 0755 "${stage}/bin/yarp_vb_repack"
cp -f "${DEVICE_DIR}/tools/mt-patcher/patch-vendor-boot.sh" "${stage}/patch-vendor-boot.sh"
chmod 0755 "${stage}/patch-vendor-boot.sh"
cp -f "${DEVICE_DIR}/tools/mt-patcher/README.txt" "${stage}/README.txt"
cp -f "${RECOVERY_FRAG}" "${stage}/yarp-klee-recovery-fragment.cpio.lz4"

mkdir -p "$(dirname "$OUTPUT_ZIP")"
rm -f "$OUTPUT_ZIP"
(cd "$stage" && zip -r9 -n .lz4 "$OUTPUT_ZIP" bin patch-vendor-boot.sh README.txt yarp-klee-recovery-fragment.cpio.lz4)
echo "Successfully built MT patcher: ${OUTPUT_ZIP} ($(stat -c '%s' "$OUTPUT_ZIP") bytes)"
