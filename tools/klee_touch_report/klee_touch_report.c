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

#include <dlfcn.h>
#include <stddef.h>
#include <stdio.h>

typedef int (*thp_main_fn)(int argc, char **argv);

static const char *const kLibPaths[] = {
    "/system/lib64/thp/libtouchreport.so",
    "/odm/lib64/libtouchreport.so",
};

int main(int argc, char **argv) {
    void *handle = NULL;
    const char *loaded_path = NULL;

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
