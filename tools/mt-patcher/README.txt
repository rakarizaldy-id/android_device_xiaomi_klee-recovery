YARP Recovery MT Manager Patcher - POCO X8 Pro / Redmi Turbo 5 (klee)
=====================================================================

Android (on-phone) version of the YARP PC Patcher, made to run from MT Manager.
It patches ANY stock vendor_boot.img (HyperOS 3, HyperOS 4 Global/CN, future
OTAs, Port ROMs, AOSP, or custom kernels) into a ready-to-flash YARP
vendor_boot.img, using exactly the same patcher as the PC version: the ROM's
kernel modules, DTB, and cmdline are kept, AVB flags are stripped, AVB-free
mi_product entries are added for HyperOS 4, and the mtu3.ko OTG fix is applied.

This tool only creates a file. It never writes to any partition.
Root is required (MT Manager must run the script as root).

English
-------
1. Extract this entire ZIP into a folder on internal storage.
2. Optional: copy your ROM's stock vendor_boot.img into that folder.
   If there is no vendor_boot.img there, the script dumps the vendor_boot of
   the currently booted slot. Choose another slot with:
     sh patch-vendor-boot.sh --slot a
     sh patch-vendor-boot.sh --slot b
     sh patch-vendor-boot.sh --slot inactive
     sh patch-vendor-boot.sh --slot both
   --slot both writes vendor_boot_YARP_a.img and vendor_boot_YARP_b.img.
3. In MT Manager, tap patch-vendor-boot.sh, choose Execute, and tick
   "Execute as root".
4. When it finishes, vendor_boot_YARP.img is saved next to the script
   (or in /sdcard/Download/YARP/ if that folder is not writable). The script
   prints the full path and SHA256 of the file.
5. Flash the result yourself via Fastboot:
     fastboot flash vendor_boot vendor_boot_YARP.img
     fastboot reboot recovery

Bahasa Indonesia
----------------
1. Ekstrak seluruh isi ZIP ini ke satu folder di penyimpanan internal.
2. Opsional: salin vendor_boot.img bawaan ROM kamu ke folder itu.
   Kalau tidak ada vendor_boot.img di sana, script akan mengambil vendor_boot
   dari slot yang sedang aktif dan menyimpannya sebagai
   vendor_boot_stock_backup.img.
3. Di MT Manager, ketuk patch-vendor-boot.sh, pilih Execute, lalu centang
   jalankan sebagai root ("Execute as root").
4. Setelah selesai, vendor_boot_YARP.img tersimpan di folder script
   (atau di /sdcard/Download/YARP/ kalau folder itu tidak bisa ditulis).
   Script menampilkan lokasi lengkap dan SHA256 file hasilnya.
5. Flash hasilnya sendiri lewat Fastboot:
     fastboot flash vendor_boot vendor_boot_YARP.img
     fastboot reboot recovery

Notes / Catatan
---------------
- Without root the script stops with an error: Android does not allow running
  the patcher binary from shared storage, and vendor_boot cannot be read.
  Use the PC Patcher (pc-patcher.zip) on a non-rooted phone.
- Tanpa root script akan berhenti dengan pesan error: Android tidak
  mengizinkan menjalankan binary patcher dari penyimpanan bersama, dan
  partisi vendor_boot tidak bisa dibaca. Di HP yang tidak di-root, pakai
  PC Patcher (pc-patcher.zip).
- If the input is a sparse image, convert it to raw first.
  Kalau input berupa sparse image, ubah dulu menjadi raw.
