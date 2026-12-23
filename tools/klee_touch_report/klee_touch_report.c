/*
 * SPDX-License-Identifier: Apache-2.0
 *
 * Minimal recovery launcher for Xiaomi's THP daemon (libtouchreport.so) on
 * POCO X8 Pro / Redmi Turbo 5 (klee, Novatek NT38771).
 *
 * Stock Xiaomi THP exports its daemon entry point as `main(int, char**)` from
 * libtouchreport.so. Launching it through a native recovery binary keeps THP
 * isolated from ROM /vendor and /odm mounts across Android versions.
 */

#define _POSIX_C_SOURCE 200809L

#include <dlfcn.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <time.h>

typedef int (*thp_main_fn)(int argc, char **argv);

static const char *const kLibPaths[] = {
    "/system/lib64/thp/libtouchreport.so",
    "/odm/lib64/libtouchreport.so",
};

static int is_odm_mounted(void) {
    FILE *fp = fopen("/proc/mounts", "r");
    if (fp == NULL) {
        return 0;
    }
    char line[512];
    int mounted = 0;
    while (fgets(line, sizeof(line), fp) != NULL) {
        if (strstr(line, " /odm ") != NULL) {
            mounted = 1;
            break;
        }
    }
    fclose(fp);
    return mounted;
}

/*
 * TWRP temporarily mounts the ROM /odm block device during fstab parsing.
 * Wait until /odm is unmounted so libtouchreport.so always opens /odm/lib64
 * and /odm/firmware from rootfs rather than holding /dev/block/dm-* busy.
 */
static void wait_for_odm_unmounted(void) {
    const struct timespec delay = {0, 100000000L}; /* 100 ms */
    for (int i = 0; i < 150 && is_odm_mounted(); i++) {
        nanosleep(&delay, NULL);
    }
}

int main(int argc, char **argv) {
    void *handle = NULL;
    const char *loaded_path = NULL;

    wait_for_odm_unmounted();

    for (size_t i = 0; i < sizeof(kLibPaths) / sizeof(kLibPaths[0]); i++) {
        handle = dlopen(kLibPaths[i], RTLD_NOW);
        if (handle != NULL) {
            loaded_path = kLibPaths[i];
            break;
        }
        fprintf(stderr, "klee_touch_report: dlopen(%s) failed: %s\n",
                kLibPaths[i], dlerror());
    }

    if (handle == NULL) {
        return 1;
    }

    dlerror();
    union {
        void *ptr;
        thp_main_fn fn;
    } entry;
    entry.ptr = dlsym(handle, "main");
    const char *err = dlerror();
    if (entry.ptr == NULL || err != NULL) {
        fprintf(stderr, "klee_touch_report: dlsym(%s, main) failed: %s\n",
                loaded_path, err ? err : "symbol not found");
        dlclose(handle);
        return 2;
    }

    int rc = entry.fn(argc, argv);
    dlclose(handle);
    return rc;
}
