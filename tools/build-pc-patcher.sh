#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Builds cross-platform static yarp_vb_repack binaries (Windows x64 + Linux x64)
# and packages the standalone PC Patcher ZIP for POCO X8 Pro / Redmi Turbo 5 (klee).
set -euo pipefail

DEVICE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
TOP_DIR="$(cd -- "${DEVICE_DIR}/../../.." && pwd -P)"
RECOVERY_FRAG="${1:?Usage: $0 <recovery.cpio.lz4> <output.zip> [test_vendor_boot.img]}"
OUTPUT_ZIP="${2:?Usage: $0 <recovery.cpio.lz4> <output.zip> [test_vendor_boot.img]}"
TEST_VENDOR_BOOT="${3:-}"

LZ4_SRC="${TOP_DIR}/external/lz4/lib"
REPACK_SRC="${DEVICE_DIR}/tools/yarp_vb_repack/yarp_vb_repack.c"

work_dir="$(mktemp -d "${TMPDIR:-/tmp}/yarp-klee-pc-patcher.XXXXXX")"
trap 'rm -rf "$work_dir"' EXIT

LZ4_FILES=(
    "${LZ4_SRC}/lz4.c"
    "${LZ4_SRC}/lz4hc.c"
    "${LZ4_SRC}/lz4frame.c"
    "${LZ4_SRC}/xxhash.c"
)

echo "=== Compiling yarp_vb_repack (static Linux x86_64) ==="
gcc -O2 -Wall -Wextra -Werror -I"${LZ4_SRC}" -c "${REPACK_SRC}" -o "${work_dir}/lin_repack.o"
lin_objs=("${work_dir}/lin_repack.o")
for f in "${LZ4_FILES[@]}"; do
    obj="${work_dir}/lin_$(basename "$f" .c).o"
    gcc -O2 -w -I"${LZ4_SRC}" -c "$f" -o "$obj"
    lin_objs+=("$obj")
done
gcc -O2 -static -s "${lin_objs[@]}" -o "${work_dir}/yarp_vb_repack_linux"
lin_info="$(file "${work_dir}/yarp_vb_repack_linux")"
echo "$lin_info"
echo "$lin_info" | grep -q 'ELF 64-bit'
echo "$lin_info" | grep -q 'statically linked'

echo "=== Compiling yarp_vb_repack (static Windows x86_64) ==="
x86_64-w64-mingw32-gcc -O2 -Wall -Wextra -Werror -D__USE_MINGW_ANSI_STDIO=1 \
    -I"${LZ4_SRC}" -c "${REPACK_SRC}" -o "${work_dir}/win_repack.o"
win_objs=("${work_dir}/win_repack.o")
for f in "${LZ4_FILES[@]}"; do
    obj="${work_dir}/win_$(basename "$f" .c).o"
    x86_64-w64-mingw32-gcc -O2 -w -I"${LZ4_SRC}" -c "$f" -o "$obj"
    win_objs+=("$obj")
done
x86_64-w64-mingw32-gcc -O2 -static -s "${win_objs[@]}" -o "${work_dir}/yarp_vb_repack.exe"
win_info="$(file "${work_dir}/yarp_vb_repack.exe")"
echo "$win_info"
echo "$win_info" | grep -q 'PE32+'
echo "$win_info" | grep -q 'x86-64'

if [[ -n "$TEST_VENDOR_BOOT" && -s "$TEST_VENDOR_BOOT" ]]; then
    echo "=== Self-testing static Linux PC patcher binary ==="
    "${work_dir}/yarp_vb_repack_linux" \
        "$TEST_VENDOR_BOOT" \
        "$RECOVERY_FRAG" \
        "${work_dir}/test_out.img"
fi

echo "=== Packaging PC Patcher ZIP ==="
stage="${work_dir}/stage"
mkdir -p "${stage}/bin"
cp -f "${work_dir}/yarp_vb_repack.exe" "${stage}/bin/yarp_vb_repack.exe"
cp -f "${work_dir}/yarp_vb_repack_linux" "${stage}/bin/yarp_vb_repack_linux"
chmod 0755 "${stage}/bin/yarp_vb_repack_linux"
cp -f "${DEVICE_DIR}/tools/pc-patcher/patch-vendor-boot.bat" "${stage}/patch-vendor-boot.bat"
cp -f "${DEVICE_DIR}/tools/pc-patcher/patch-vendor-boot.sh" "${stage}/patch-vendor-boot.sh"
chmod 0755 "${stage}/patch-vendor-boot.sh"
cp -f "${DEVICE_DIR}/tools/pc-patcher/README.txt" "${stage}/README.txt"
cp -f "${RECOVERY_FRAG}" "${stage}/yarp-klee-recovery-fragment.cpio.lz4"

mkdir -p "$(dirname "$OUTPUT_ZIP")"
rm -f "$OUTPUT_ZIP"
(cd "$stage" && zip -r9 -n .lz4 "$OUTPUT_ZIP" bin patch-vendor-boot.bat patch-vendor-boot.sh README.txt yarp-klee-recovery-fragment.cpio.lz4)
echo "Successfully built PC patcher: ${OUTPUT_ZIP} ($(stat -c '%s' "$OUTPUT_ZIP") bytes)"
