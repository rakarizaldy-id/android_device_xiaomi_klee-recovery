# YARP Recovery — POCO X8 Pro / Redmi Turbo 5 (`klee`)

[![Build YARP Recovery](https://github.com/rakarizaldy-id/android_device_xiaomi_klee-recovery/actions/workflows/build.yml/badge.svg)](https://github.com/rakarizaldy-id/android_device_xiaomi_klee-recovery/actions/workflows/build.yml)
![Android](https://img.shields.io/badge/Android-16%20(twrp--16.0)-blue)
![License](https://img.shields.io/badge/License-Apache--2.0-green)

Device tree for building **YARP Recovery (`twrp-16.0`)** for **POCO X8 Pro / Redmi Turbo 5 (`klee`)**.

## Device Specifications

| Feature | Specification |
| --- | --- |
| **Device** | POCO X8 Pro / Redmi Turbo 5 (`2511FPC34G`) |
| **Codename** | `klee` |
| **Chipset** | MediaTek Dimensity 8500-Ultra (`MT6899`) |
| **Architecture** | ARM64 (`armv9-a`) |
| **Display** | 6.59" `1268 x 2756` AMOLED |
| **Partition Layout** | Virtual A/B (`vendor_boot` v4) |

## Release Files

| File | Target ROM | Usage |
| --- | --- | --- |
| `YARP-twrp16-klee-<ver>-universal-installer.zip` | **Universal (All ROMs)** — HyperOS 3, HyperOS 4, Port ROMs (ColorOS / OriginOS / Flyme / OneUI), AOSP, Custom Kernels | **Recommended.** Flash in recovery to patch the installed ROM's `vendor_boot` in-place while preserving its kernel modules, DTB, and cmdline (supports LZ4 & GZIP ramdisks, strips AVB automatically). |
| `YARP-twrp16-klee-<ver>-HOS3-vendor_boot.img` | **HyperOS 3** (Android 16, kernel `6.6.102`) | First-time Fastboot installation on HyperOS 3. |
| `YARP-twrp16-klee-<ver>-HOS4-vendor_boot.img` | **HyperOS 4 (`OS4.0.8.0`)** (Android 17, kernel `6.6.118`) | First-time Fastboot installation on HyperOS 4. |

## Installation

> [!WARNING]
> Ensure your bootloader is unlocked and always back up your stock `vendor_boot.img` before flashing. Do not flash an `HOS3` `.img` onto HyperOS 4 (`OS4.0.8.0+`) or vice versa without using the universal installer ZIP, as out-of-tree kernel module CRCs differ between HyperOS 3 and HyperOS 4.

### Option 1: Universal Installer ZIP (Recommended — HyperOS 3 / 4 / Ports / AOSP)

If you already have a custom recovery installed, or immediately after flashing any ROM / OTA / custom kernel:

1. Flash `YARP-twrp16-klee-<ver>-universal-installer.zip` in recovery.
2. Reboot to recovery or system.

### Option 2: First-Time Install via Fastboot

- **On HyperOS 3 (Android 16):**
  ```bash
  fastboot flash vendor_boot YARP-twrp16-klee-<ver>-HOS3-vendor_boot.img
  fastboot reboot recovery
  ```
- **On HyperOS 4 (`OS4.0.8.0`, Android 17):**
  ```bash
  fastboot flash vendor_boot YARP-twrp16-klee-<ver>-HOS4-vendor_boot.img
  fastboot reboot recovery
  ```
- **On Port ROMs (ColorOS / OriginOS / etc.), AOSP, or other HyperOS updates:**
  1. Flash either `.img` via Fastboot to boot into YARP.
  2. Inside YARP, flash your ROM's stock `vendor_boot.img` to the `Vendor Boot` partition.
  3. **Before rebooting**, flash `YARP-twrp16-klee-<ver>-universal-installer.zip`.
  4. Reboot to system.

### Restore Stock Recovery

```bash
fastboot flash vendor_boot vendor_boot_stock.img
fastboot reboot
```

## Credits & License

- **[TWRP-Test / YARP](https://github.com/TWRP-Test)** & **AOSP**
- Licensed under the **Apache License 2.0** — see [`LICENSE`](LICENSE).
