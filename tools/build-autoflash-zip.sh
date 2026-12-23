#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
# Packages the prebuilt AutoFlash-Partition.zip embedded in YARP ramdisk.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
DEVICE_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
OUT_ZIP="${1:-$DEVICE_DIR/recovery/root/system/etc/yarp/AutoFlash-Partition.zip}"

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$WORK/META-INF/com/google/android"
cp "$SCRIPT_DIR/autoflash/update-binary" "$WORK/META-INF/com/google/android/update-binary"
cp "$SCRIPT_DIR/autoflash/updater-script" "$WORK/META-INF/com/google/android/updater-script"
chmod 0755 "$WORK/META-INF/com/google/android/update-binary"

mkdir -p "$(dirname "$OUT_ZIP")"
rm -f "$OUT_ZIP"
(cd "$WORK" && zip -q -r -9 "$OUT_ZIP" META-INF)
ls -lh "$OUT_ZIP"
