YARP Recovery PC Patcher — POCO X8 Pro / Redmi Turbo 5 (klee)
=============================================================

Patch ANY stock vendor_boot.img (HyperOS 3, HyperOS 4 Global/CN, future OTAs,
Port ROMs, AOSP, or custom kernels) into a ready-to-flash YARP vendor_boot.img
while preserving the ROM's exact kernel modules, DTB, and cmdline, stripping
AVB flags, and inserting AVB-free mi_product entries for HyperOS 4.

Windows (no Python or extra tools required)
-------------------------------------------
1. Extract this entire ZIP archive into a folder.
2. Drag and drop your ROM's stock `vendor_boot.img` onto `patch-vendor-boot.bat`
   (or place `vendor_boot.img` in this folder and double-click `patch-vendor-boot.bat`).
3. Flash the generated `*_YARP.img` via Fastboot:
     fastboot flash vendor_boot vendor_boot_YARP.img
     fastboot reboot recovery

Linux / WSL
-----------
1. Extract this entire ZIP archive.
2. Run:
     chmod +x patch-vendor-boot.sh bin/yarp_vb_repack_linux
     ./patch-vendor-boot.sh /path/to/vendor_boot.img
3. Flash the generated `*_YARP.img` via Fastboot.

Cara Pakai (Bahasa Indonesia)
-----------------------------
1. Ekstrak seluruh isi ZIP ini ke satu folder.
2. Di Windows: tarik (drag & drop) file `vendor_boot.img` bawaan ROM apa saja
   ke atas `patch-vendor-boot.bat` (atau taruh `vendor_boot.img` di folder ini
   lalu klik dua kali `patch-vendor-boot.bat`).
3. Flash file hasil `*_YARP.img` lewat Fastboot:
     fastboot flash vendor_boot vendor_boot_YARP.img
     fastboot reboot recovery
