#!/system/bin/sh
# SPDX-License-Identifier: Apache-2.0
# Expose MTK preloader boot regions as preloader_raw_a/b for A/B OTA installs.
# mtk_plpath_utils creates /dev/block/mapper/pl_{a,b} and may ask init to link
# the UFS boot LUNs; update_engine_sideload opens /dev/block/by-name/<part>_<slot>
# and fails immediately with kInstallDeviceOpenError if preloader_raw_* is missing.

log_msg() {
    log -t map-preloader "$1" 2>/dev/null || printf '%s\n' "$1"
}

wait_for() {
    path="$1"
    n=0
    while [ "$n" -lt 50 ]; do
        [ -e "$path" ] && return 0
        sleep 0.1
        n=$((n + 1))
    done
    return 1
}

ensure_dir() {
    [ -d "$1" ] || mkdir -p "$1" 2>/dev/null || true
}

link_preloader() {
    src="$1"
    dst="$2"
    [ -e "$src" ] || return 1
    ensure_dir "${dst%/*}"
    if [ -L "$dst" ]; then
        cur="$(readlink "$dst" 2>/dev/null)"
        [ "$cur" = "$src" ] && return 0
        rm -f "$dst" 2>/dev/null || true
    elif [ -e "$dst" ]; then
        # GPT/ueventd node already present; leave it unless it is unusable.
        return 0
    fi
    ln -sf "$src" "$dst" 2>/dev/null
}

# Wait until UFS user/boot LUNs or the mapper nodes exist.
wait_for /dev/block/sda || wait_for /dev/block/mmcblk0boot0 || true

if [ -x /system/bin/mtk_plpath_utils ]; then
    /system/bin/mtk_plpath_utils >/dev/null 2>&1 || true
fi

# Give the helper a moment to publish mapper nodes and boot-LUN properties.
n=0
while [ "$n" -lt 50 ]; do
    [ -e /dev/block/mapper/pl_a ] && [ -e /dev/block/mapper/pl_b ] && break
    sleep 0.1
    n=$((n + 1))
done

ensure_rw_pl() {
    name="$1"
    dev="/dev/block/mapper/$name"
    [ -e "$dev" ] || return 0
    ro="$(blockdev --getro "$dev" 2>/dev/null || echo 0)"
    [ "$ro" = "1" ] || return 0

    blockdev --setrw "$dev" >/dev/null 2>&1 || true
    ro="$(blockdev --getro "$dev" 2>/dev/null || echo 1)"
    if [ "$ro" = "0" ]; then
        log_msg "$name unlocked to RW via blockdev"
        return 0
    fi

    # mtk_plpath_utils creates the active slot's DM device with DM_READONLY_FLAG.
    # Recreate the linear mapping in RW mode so full ROM ZIPs can flash both slots.
    tbl="$(dmctl table "$name" 2>/dev/null | grep 'linear,' | head -n 1)"
    if [ -n "$tbl" ]; then
        range="$(printf '%s\n' "$tbl" | awk '{print $1}' | tr -d ':')"
        start="${range%-*}"
        end="${range#*-}"
        majmin="$(printf '%s\n' "$tbl" | awk '{print $3}')"
        off="$(printf '%s\n' "$tbl" | awk '{print $4}')"
        if [ -n "$start" ] && [ -n "$end" ] && [ -n "$majmin" ] && [ -n "$off" ]; then
            len=$((end - start))
            if [ "$len" -gt 0 ]; then
                dmctl delete "$name" >/dev/null 2>&1 || true
                if dmctl create "$name" rw "$start" "$len" linear "$majmin" "$off" >/dev/null 2>&1; then
                    log_msg "$name recreated RW ($len sectors on $majmin+$off)"
                    return 0
                fi
            fi
        fi
    fi
    log_msg "warning: $name remains read-only"
}

PL_A=""
PL_B=""
[ -e /dev/block/mapper/pl_a ] && PL_A=/dev/block/mapper/pl_a
[ -e /dev/block/mapper/pl_b ] && PL_B=/dev/block/mapper/pl_b

if [ -z "$PL_A" ] || [ -z "$PL_B" ]; then
    log_msg "preloader mapper nodes missing (pl_a=${PL_A:-none} pl_b=${PL_B:-none})"
    exit 0
fi

ensure_rw_pl pl_a
ensure_rw_pl pl_b

for dir in \
    /dev/block/by-name \
    /dev/block/bootdevice/by-name \
    /dev/block/platform/bootdevice/by-name \
    /dev/block/platform/soc/112b0000.ufshci/by-name
do
    ensure_dir "$dir"
    link_preloader "$PL_A" "$dir/preloader_raw_a" || true
    link_preloader "$PL_B" "$dir/preloader_raw_b" || true
done

SLOT="$(getprop ro.boot.slot_suffix 2>/dev/null)"
case "$SLOT" in
    _a|_b) ;;
    a|b) SLOT="_$SLOT" ;;
    *) SLOT="" ;;
esac
if [ -n "$SLOT" ]; then
    if [ "$SLOT" = "_a" ]; then
        link_preloader "$PL_A" /dev/block/by-name/preloader_raw || true
    else
        link_preloader "$PL_B" /dev/block/by-name/preloader_raw || true
    fi
fi

if [ -e /dev/block/by-name/preloader_raw_a ] && [ -e /dev/block/by-name/preloader_raw_b ]; then
    log_msg "preloader_raw_a/b ready for A/B OTA"
else
    log_msg "preloader_raw by-name links still missing after map"
fi
exit 0
