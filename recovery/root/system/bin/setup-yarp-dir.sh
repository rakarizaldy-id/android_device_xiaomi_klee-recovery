#!/system/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Populate /sdcard/YARP Recovery/ with the prebuilt AutoFlash-Partition.zip
# after /data decryption completes.

SRC_ZIP="/system/etc/yarp/AutoFlash-Partition.zip"
[ -f "$SRC_ZIP" ] || exit 0

# Wait briefly for /data/media/0 to become writable after decrypt
i=0
while [ "$i" -lt 10 ]; do
    [ -d /data/media/0 ] && [ -w /data/media/0 ] && break
    sleep 1
    i=$((i + 1))
done

[ -d /data/media/0 ] && [ -w /data/media/0 ] || exit 0

DST_DIR="/data/media/0/YARP Recovery"
DST_ZIP="$DST_DIR/AutoFlash-Partition.zip"
README="$DST_DIR/README.txt"

mkdir -p "$DST_DIR" 2>/dev/null || exit 0
chmod 0775 "$DST_DIR" 2>/dev/null || true
chown 1023:1023 "$DST_DIR" 2>/dev/null || true

if [ ! -f "$DST_ZIP" ] || ! cmp -s "$SRC_ZIP" "$DST_ZIP" 2>/dev/null; then
    cp -f "$SRC_ZIP" "$DST_ZIP" 2>/dev/null || exit 0
    chmod 0664 "$DST_ZIP" 2>/dev/null || true
    chown 1023:1023 "$DST_ZIP" 2>/dev/null || true
fi

if [ ! -f "$README" ]; then
    cat > "$README" <<'EOF'
YARP Recovery — AutoFlash Partition Folder
==========================================
Drop any partition .img file here (for example: product.img, system.img,
vendor.img, mi_product.img, system_ext.img, odm.img, boot.img, init_boot.img,
dtbo.img, vbmeta.img, or super.img), then flash AutoFlash-Partition.zip in
YARP Recovery (Install -> YARP Recovery -> AutoFlash-Partition.zip).

- Supports HyperOS, AOSP/GSI, and Port ROMs (raw & sparse .img)
- Automatically resizes dynamic partitions inside super via lptools
- Targets the active A/B slot automatically
EOF
    chmod 0664 "$README" 2>/dev/null || true
    chown 1023:1023 "$README" 2>/dev/null || true
fi

exit 0
