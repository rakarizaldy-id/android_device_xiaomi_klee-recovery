#!/usr/bin/env python3
"""
Future-proofing utility for POCO X8 Pro (klee):
Takes ANY stock vendor_boot.img (e.g. from a future HyperOS 4 / Android 17 update),
strips duplicated MIUI stock recovery bloat from its PLATFORM fragment (keeping ONLY
first_stage_ramdisk/* and lib/modules/* + adding eSE modules to modules.load.recovery),
preserves the new ROM's DTB and header/cmdline, and packs YARP's recovery.cpio.lz4
as fragment 1 (RECOVERY).

Requires: lz4, mkbootimg, avbtool in PATH (standard on Linux / WSL2 / GitHub Actions).
"""
import argparse
import gzip
import shutil
import struct
import subprocess
import tempfile
from pathlib import Path

VENDOR_BOOT_PARTITION_SIZE = 67108864


def align(v: int, p: int) -> int:
    return ((v + p - 1) // p) * p


def pad4(b: bytes) -> bytes:
    rem = len(b) % 4
    return b + (b"\x00" * (4 - rem) if rem else b"")


def make_cpio_entry(name: str, mode: int, data: bytes = b"") -> bytes:
    nb = name.encode("utf-8") + b"\x00"
    hdr = (
        f"070701{1:08x}{mode:08x}{0:08x}{0:08x}{1:08x}{0:08x}"
        f"{len(data):08x}{0:08x}{0:08x}{0:08x}{0:08x}{len(nb):08x}{0:08x}"
    ).encode("ascii")
    return pad4(hdr + nb) + pad4(data)


def strip_avb_from_fstab(text: str) -> str:
    has_mi_product = any(
        len(ln.split()) >= 2
        and ln.split()[0] == "mi_product"
        and ln.split()[1] == "/mnt/vendor/mi_product"
        for ln in text.splitlines()
        if ln.strip() and not ln.strip().startswith("#")
    )
    injected = has_mi_product
    out_lines = []
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            out_lines.append(line)
            continue
        parts = line.split()
        if len(parts) >= 5:
            if not injected and parts[0] == "mi_ext" and parts[1] == "/mnt/vendor/mi_ext":
                out_lines.append(
                    "mi_product /mnt/vendor/mi_product erofs ro wait,slotselect,logical,first_stage_mount,nofail"
                )
                out_lines.append(
                    "mi_product /mnt/vendor/mi_product ext4 ro wait,slotselect,logical,first_stage_mount,nofail"
                )
                injected = True
            flags = [
                tok for tok in parts[4].split(",")
                if tok and tok != "avb" and not tok.startswith("avb=") and not tok.startswith("avb_keys=")
            ]
            parts[4] = ",".join(flags) if flags else "defaults"
            out_lines.append(" ".join(parts))
        else:
            out_lines.append(line)
    return "\n".join(out_lines) + "\n"


def patch_mtu3_otg_offload(ko_bytes: bytes) -> bytes:
    if len(ko_bytes) < 64 or ko_bytes[:4] != b"\x7fELF" or ko_bytes[4] != 2 or ko_bytes[5] != 1:
        return ko_bytes
    e_type, e_machine = struct.unpack_from("<HH", ko_bytes, 16)
    if e_type != 1 or e_machine != 183:
        return ko_bytes
    shoff = struct.unpack_from("<Q", ko_bytes, 40)[0]
    shent, shnum, shstrndx = struct.unpack_from("<HHH", ko_bytes, 58)
    if shent < 64 or shnum == 0 or shstrndx >= shnum or shoff + shnum * shent > len(ko_bytes):
        return ko_bytes
    shs = [struct.unpack_from("<IIQQQQIIQQ", ko_bytes, shoff + i * shent) for i in range(shnum)]
    shstr = ko_bytes[shs[shstrndx][4]:shs[shstrndx][4] + shs[shstrndx][5]]
    sec_names = [shstr[sh[0]:shstr.find(b"\x00", sh[0])].decode("ascii", "ignore") for sh in shs]
    if ".text" not in sec_names or ".rela.text" not in sec_names:
        return ko_bytes
    text_idx = sec_names.index(".text")
    rela_idx = sec_names.index(".rela.text")
    sym_idxs = [i for i, sh in enumerate(shs) if sh[1] == 2]
    if not sym_idxs:
        return ko_bytes
    sym_sh = shs[sym_idxs[0]]
    str_sh = shs[sym_sh[6]]
    strtab = ko_bytes[str_sh[4]:str_sh[4] + str_sh[5]]
    text_off, text_sz = shs[text_idx][4], shs[text_idx][5]
    syms = []
    fn_off = fn_sz = 0
    for off in range(0, sym_sh[5], 24):
        st_name, _, _, st_shndx, st_value, st_size = struct.unpack_from("<IBBHQQ", ko_bytes, sym_sh[4] + off)
        sn = strtab[st_name:strtab.find(b"\x00", st_name)].decode("ascii", "ignore")
        syms.append((st_shndx, st_value))
        if st_shndx == text_idx and sn == "ssusb_set_mode":
            fn_off, fn_sz = st_value, st_size
    if fn_sz < 16 or fn_off + fn_sz > text_sz:
        return ko_bytes
    rela_sh = shs[rela_idx]
    offload_ref_off = 0
    for off in range(0, rela_sh[5], 24):
        r_off, r_info, r_addend = struct.unpack_from("<QQq", ko_bytes, rela_sh[4] + off)
        if not (fn_off <= r_off < fn_off + fn_sz):
            continue
        r_sym = r_info >> 32
        if r_sym >= len(syms) or r_addend < 0:
            continue
        ssec, sval = syms[r_sym]
        if ssec >= len(shs):
            continue
        toff, tsz = shs[ssec][4], shs[ssec][5]
        rel_pos = sval + r_addend
        if rel_pos + 17 <= tsz and ko_bytes[toff + rel_pos:toff + rel_pos + 17] == b"offload not ready":
            offload_ref_off = r_off
            break
    if not offload_ref_off:
        return ko_bytes
    out = bytearray(ko_bytes)
    for off in range(fn_off, fn_off + fn_sz - 12, 4):
        i0, i1, i2, i3 = struct.unpack_from("<4I", out, text_off + off)
        if (i0 & 0xFFC00000) != 0x39400000:
            continue
        if (i1 & 0xFF000000) != 0x34000000 or (i1 & 0x1F) != (i0 & 0x1F) or ((i1 >> 5) & 0x7FFFF) != 3:
            continue
        if (i2 & 0xFFC00000) != 0xF9400000 or ((i2 >> 5) & 0x1F) != ((i0 >> 5) & 0x1F):
            continue
        if i3 == 0xD503201F:
            return ko_bytes
        if (i3 & 0xFF000000) != 0xB4000000 or (i3 & 0x1F) != (i2 & 0x1F):
            continue
        imm19 = (i3 >> 5) & 0x7FFFF
        if imm19 & 0x40000:
            imm19 -= 0x80000
        target = off + 12 + imm19 * 4
        if fn_off <= target <= offload_ref_off and offload_ref_off - target <= 32:
            struct.pack_into("<I", out, text_off + off + 12, 0xD503201F)
            return bytes(out)
    return ko_bytes


def filter_platform_cpio(cpio_bytes: bytes) -> bytes:
    extra_mods = [
        "nxp_i2c.ko", "p73.ko", "tms_device_modules.ko",
        "xiaomi_touch_klee.ko", "nt38771_touch_klee.ko",
    ]
    present_mods = set()
    pos, n = 0, len(cpio_bytes)
    while pos + 110 <= n:
        if cpio_bytes[pos:pos + 6] not in (b"070701", b"070702"):
            nxt = cpio_bytes.find(b"070701", pos + 1)
            if nxt == -1:
                break
            pos = nxt
            continue
        hdr = cpio_bytes[pos:pos + 110].decode("ascii")
        fsz = int(hdr[54:62], 16)
        nsz = int(hdr[94:102], 16)
        name = cpio_bytes[pos + 110:pos + 110 + nsz - 1].decode("utf-8", errors="replace")
        dstart = align(pos + 110 + nsz, 4)
        pos = align(dstart + fsz, 4)
        if name == "TRAILER!!!":
            break
        clean = name.lstrip("/")
        if clean.startswith("lib/modules/"):
            present_mods.add(clean[len("lib/modules/"):])

    pos = 0
    out = []
    while pos + 110 <= n:
        if cpio_bytes[pos:pos + 6] not in (b"070701", b"070702"):
            nxt = cpio_bytes.find(b"070701", pos + 1)
            if nxt == -1:
                break
            pos = nxt
            continue
        hdr = cpio_bytes[pos:pos + 110].decode("ascii")
        mode = int(hdr[14:22], 16)
        fsz = int(hdr[54:62], 16)
        nsz = int(hdr[94:102], 16)
        name = cpio_bytes[pos + 110:pos + 110 + nsz - 1].decode("utf-8", errors="replace")
        dstart = align(pos + 110 + nsz, 4)
        data = cpio_bytes[dstart:dstart + fsz]
        pos = align(dstart + fsz, 4)
        if name == "TRAILER!!!":
            continue
        clean = name.lstrip("/")
        keep = (
            clean == "first_stage_ramdisk"
            or clean.startswith("first_stage_ramdisk/")
            or clean == "lib"
            or clean.startswith("lib/")
            or clean == "overlay.d"
            or clean.startswith("overlay.d/")
            or clean.startswith("fstab.")
            or clean.startswith("etc/fstab.")
        )
        if keep:
            is_fstab = (
                clean.startswith("first_stage_ramdisk/fstab.")
                or clean.startswith("first_stage_ramdisk/system/etc/fstab.")
                or clean.startswith("first_stage_ramdisk/vendor/etc/fstab.")
                or clean.startswith("etc/fstab.")
                or clean.startswith("fstab.")
            )
            if is_fstab and (mode & 0o170000) == 0o100000:
                data = strip_avb_from_fstab(data.decode("utf-8", errors="replace")).encode("utf-8")
            elif clean == "lib/modules/modules.load.recovery":
                lines = [ln.strip() for ln in data.decode("utf-8", errors="replace").splitlines() if ln.strip()]
                for m in extra_mods:
                    if m in present_mods and m not in lines:
                        lines.append(m)
                data = ("\n".join(lines) + "\n").encode("utf-8")
            elif clean == "lib/modules/mtu3.ko" and (mode & 0o170000) == 0o100000:
                data = patch_mtu3_otg_offload(data)
            out.append(make_cpio_entry(clean, mode, data))
    out.append(make_cpio_entry("TRAILER!!!", 0, b""))
    return b"".join(out)


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--stock-vendor-boot", required=True, type=Path)
    ap.add_argument("--yarp-recovery-lz4", required=True, type=Path)
    ap.add_argument("--output", required=True, type=Path)
    args = ap.parse_args()

    raw = args.stock_vendor_boot.read_bytes()
    assert raw[:8] == b"VNDRBOOT", "Not a vendor_boot image"
    hdr_ver, page_size, kernel_addr, ramdisk_addr, vram_size = struct.unpack_from("<5I", raw, 8)
    assert hdr_ver == 4, f"Expected vendor_boot v4, got v{hdr_ver}"
    cmdline = raw[28:28 + 2048].split(b"\x00", 1)[0].decode("utf-8")
    tags_addr = struct.unpack_from("<I", raw, 2076)[0]
    hdr_size, dtb_size, dtb_addr = struct.unpack_from("<IIQ", raw, 2096)
    table_size, entry_num, entry_size, bootconfig_size = struct.unpack_from("<4I", raw, 2112)

    off = align(hdr_size, page_size)
    vram_blob = raw[off:off + vram_size]
    off += align(vram_size, page_size)
    dtb_blob = raw[off:off + dtb_size]
    off += align(dtb_size, page_size)
    table_blob = raw[off:off + table_size]

    plat_frag = None
    for i in range(entry_num):
        e = table_blob[i * entry_size:(i + 1) * entry_size]
        r_sz, r_off, r_type = struct.unpack_from("<3I", e, 0)
        if r_type == 1:
            plat_frag = vram_blob[r_off:r_off + r_sz]
            break
    assert plat_frag is not None, "PLATFORM ramdisk fragment not found in stock vendor_boot"

    with tempfile.TemporaryDirectory(prefix="klee-inject-") as td:
        tdp = Path(td)
        (tdp / "plat.raw").write_bytes(plat_frag)
        if plat_frag[:2] == b"\x1f\x8b":
            plat_cpio = gzip.decompress(plat_frag)
        else:
            subprocess.run(["lz4", "-d", "-f", str(tdp / "plat.raw"), str(tdp / "plat.cpio")], check=True)
            plat_cpio = (tdp / "plat.cpio").read_bytes()
        clean_cpio = filter_platform_cpio(plat_cpio)
        (tdp / "plat_clean.cpio").write_bytes(clean_cpio)
        subprocess.run(["lz4", "-l", "-12", "-f", str(tdp / "plat_clean.cpio"), str(tdp / "plat_clean.lz4")], check=True)
        (tdp / "dtb.img").write_bytes(dtb_blob)

        base = kernel_addr - 0x00008000
        unsigned = tdp / "vendor_boot.img"
        subprocess.run([
            "mkbootimg",
            "--dtb", str(tdp / "dtb.img"),
            "--base", hex(base),
            "--pagesize", str(page_size),
            "--vendor_cmdline", cmdline,
            "--header_version", "4",
            "--kernel_offset", hex(kernel_addr - base),
            "--ramdisk_offset", hex(ramdisk_addr - base),
            "--tags_offset", hex(tags_addr - base),
            "--dtb_offset", hex(dtb_addr - base),
            "--ramdisk_type", "platform",
            "--ramdisk_name", "",
            "--vendor_ramdisk_fragment", str(tdp / "plat_clean.lz4"),
            "--ramdisk_type", "recovery",
            "--ramdisk_name", "recovery",
            "--vendor_ramdisk_fragment", str(args.yarp_recovery_lz4),
            "--vendor_boot", str(unsigned),
        ], check=True)
        subprocess.run([
            "avbtool", "add_hash_footer",
            "--image", str(unsigned),
            "--partition_size", str(VENDOR_BOOT_PARTITION_SIZE),
            "--partition_name", "vendor_boot",
        ], check=True)
        args.output.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(unsigned, args.output)
        print(f"Repacked {args.output} ({args.output.stat().st_size} bytes)")


if __name__ == "__main__":
    main()
