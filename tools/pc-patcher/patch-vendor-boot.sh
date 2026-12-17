#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Patch ANY stock vendor_boot.img for POCO X8 Pro / Redmi Turbo 5 (klee) on Linux/WSL.
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPACK="${SCRIPT_DIR}/bin/yarp_vb_repack_linux"
FRAG="${SCRIPT_DIR}/yarp-klee-recovery-fragment.cpio.lz4"
INPUT="${1:-}"

if [[ -z "$INPUT" && -f "${SCRIPT_DIR}/vendor_boot.img" ]]; then
    INPUT="${SCRIPT_DIR}/vendor_boot.img"
fi

if [[ -z "$INPUT" ]]; then
    echo "Usage: $0 <stock_vendor_boot.img> [output_vendor_boot.img]"
    echo "  Or place vendor_boot.img in this folder and run $0"
    exit 2
fi

[[ -f "$INPUT" ]] || { echo "ERROR: File not found: $INPUT" >&2; exit 1; }
[[ -f "$REPACK" ]] || { echo "ERROR: Missing $REPACK" >&2; exit 1; }
[[ -x "$REPACK" ]] || chmod 0755 "$REPACK"
[[ -s "$FRAG" ]] || { echo "ERROR: Missing $FRAG" >&2; exit 1; }

OUTPUT="${2:-${INPUT%.img}_YARP.img}"
echo "Input  : $INPUT"
echo "Output : $OUTPUT"
"$REPACK" "$INPUT" "$FRAG" "$OUTPUT"
echo ""
echo "Done! Flash via Fastboot:"
echo "  fastboot flash vendor_boot \"$OUTPUT\""
echo "  fastboot reboot recovery"
