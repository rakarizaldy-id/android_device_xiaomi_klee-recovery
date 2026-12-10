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

## Installation

> [!WARNING]
> Ensure your bootloader is unlocked and always back up your stock `vendor_boot.img` before flashing.

```bash
fastboot flash vendor_boot YARP-twrp16-klee-<version>-vendor_boot.img
fastboot reboot recovery
```

For custom ROMs, ROM ports, or after flashing a ROM update in recovery, flash `YARP-twrp16-klee-<version>-universal-installer.zip` directly in recovery before rebooting to preserve the installed ROM's kernel and boot layout.

To restore stock recovery:

```bash
fastboot flash vendor_boot vendor_boot_stock.img
fastboot reboot
```

## Credits & License

- **[TWRP-Test / YARP](https://github.com/TWRP-Test)** & **AOSP**
- Licensed under the **Apache License 2.0** — see [`LICENSE`](LICENSE).
