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
| `YARP-twrp16-klee-<ver>-universal-installer.zip` | **Universal (All ROMs)** — HyperOS 3, HyperOS 4 Global/CN, Port ROMs (ColorOS / OriginOS / Flyme / OneUI), AOSP, Custom Kernels | **Recommended (in recovery).** Patches the installed ROM's `vendor_boot` in-place while preserving its kernel modules, DTB, and cmdline (supports LZ4 & GZIP, strips AVB, and adds AVB-free `mi_product` entries for HyperOS 4). |
| `YARP-twrp16-klee-<ver>-pc-patcher.zip` | **Universal (All ROMs — from PC)** | Standalone Windows (`patch-vendor-boot.bat`) & Linux (`patch-vendor-boot.sh`) tool. Drag and drop ANY stock `vendor_boot.img` to generate a matching YARP `vendor_boot` image in seconds without Python or extra dependencies. |
| `YARP-twrp16-klee-<ver>-HOS3-vendor_boot.img` | **HyperOS 3** (`OS3.0.305+`, Android 16) / AOSP on HOS3 vendor | First-time Fastboot installation on HyperOS 3. |
| `YARP-twrp16-klee-<ver>-HOS4-Global-vendor_boot.img` | **HyperOS 4 Global** (`OS4.0.3.0.XPJMIXM`, Android 17) | First-time Fastboot installation on HyperOS 4 Global. |
| `YARP-twrp16-klee-<ver>-HOS4-CN-vendor_boot.img` | **HyperOS 4 China** (`OS4.0.8.0.XPJCNXM`, Android 17) / Port ROMs on HOS4 CN | First-time Fastboot installation on HyperOS 4 CN. |

## Installation

> [!WARNING]
> Ensure your bootloader is unlocked and always back up your stock `vendor_boot.img` before flashing. Match the prebuilt Fastboot `.img` to your ROM base (`HOS3`, `HOS4-Global`, or `HOS4-CN`), or use the **Universal Installer ZIP** / **PC Patcher** for any other ROM or OTA update so out-of-tree `/vendor_dlkm` kernel module CRCs stay aligned.

### Option 1: Universal Installer ZIP (Recommended — All ROMs)

If you already have a custom recovery installed, or immediately after flashing any ROM / OTA / custom kernel:

1. Flash `YARP-twrp16-klee-<ver>-universal-installer.zip` in recovery. The installer patches both `vendor_boot_a` and `vendor_boot_b`, each from that slot's own image.
2. Reboot to recovery or system.

When an A/B `payload.bin` ROM is installed or sideloaded from YARP, recovery repacks the inactive slot's new `vendor_boot` automatically and prints `YARP auto-patched to slot _a` or `YARP auto-patched to slot _b`.

### Option 2: Universal PC Patcher (Any ROM / Future OTA from PC)

1. Extract `YARP-twrp16-klee-<ver>-pc-patcher.zip`.
2. Drag and drop your ROM's stock `vendor_boot.img` onto `patch-vendor-boot.bat` (Windows) or run `./patch-vendor-boot.sh vendor_boot.img` (Linux/WSL).
3. Flash the generated `*_YARP.img`:
   ```bash
   fastboot flash vendor_boot vendor_boot_YARP.img
   fastboot reboot recovery
   ```

### Option 3: Prebuilt Fastboot Images

- **HyperOS 3 (Android 16):**
  ```bash
  fastboot flash vendor_boot YARP-twrp16-klee-<ver>-HOS3-vendor_boot.img
  fastboot reboot recovery
  ```
- **HyperOS 4 Global (`OS4.0.3.0.XPJMIXM`, Android 17):**
  ```bash
  fastboot flash vendor_boot YARP-twrp16-klee-<ver>-HOS4-Global-vendor_boot.img
  fastboot reboot recovery
  ```
- **HyperOS 4 CN (`OS4.0.8.0.XPJCNXM`, Android 17):**
  ```bash
  fastboot flash vendor_boot YARP-twrp16-klee-<ver>-HOS4-CN-vendor_boot.img
  fastboot reboot recovery
  ```

### Restore Stock Recovery

```bash
fastboot flash vendor_boot vendor_boot_stock.img
fastboot reboot
```

## Credits & License

- **[TWRP-Test / YARP](https://github.com/TWRP-Test)** & **AOSP**
- Licensed under the **Apache License 2.0** — see [`LICENSE`](LICENSE).
