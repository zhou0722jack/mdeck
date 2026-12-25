// SPDX-License-Identifier: GPL-3.0-or-later
// Host-only runner for trusted test binaries.
// run-elf [--overlay-in FILE] [--overlay-out NEW_FILE] ELF /guest/argv0 [args...]
#define _CRT_SECURE_NO_WARNINGS
#include "NGInternal.h"
#include "RootImage.h"
#include "GuestOverlay.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <fcntl.h>
#include <io.h>
#endif

static uint8_t *read_image(const char *path, size_t *size) {
    FILE *f = fopen(path, "rb");
    if (!f || fseek(f, 0, SEEK_END)) exit(125);
    long n = ftell(f);
    if (n <= 0 || n > 512 * 1024 * 1024) exit(125);
    rewind(f);
    uint8_t *data = malloc((size_t)n);
    if (!data || fread(data, 1, (size_t)n, f) != (size_t)n) exit(125);
    fclose(f);
    *size = (size_t)n;
    return data;
}

static bool save_overlay(const NGGuest *guest, const char *path) {
    uint8_t *bytes;
    size_t n;
    if (ng_overlay_export(guest, &bytes, &n)) return false;
    FILE *f = fopen(path, "wbx");
    bool ok = f && fwrite(bytes, 1, n, f) == n;
    if (f && fclose(f)) ok = false;
    free(bytes);
    return ok;
}

int main(int argc, char **argv) {
    if (argc < 3) return 125;
#ifdef _WIN32
    _setmode(_fileno(stdout), _O_BINARY);
    _setmode(_fileno(stderr), _O_BINARY);
#endif
    const char *overlay_in = NULL, *overlay_out = NULL;
    while (!strcmp(argv[1], "--overlay-in") || !strcmp(argv[1], "--overlay-out")) {
        if (argc < 5) return 125;
        const char **slot = !strcmp(argv[1], "--overlay-in") ? &overlay_in : &overlay_out;
        if (*slot) return 125;
        *slot = argv[2];
        argc -= 2;
        argv += 2;
    }
    size_t n, ld_size = 0;
    uint8_t *ld = NULL;
    if (!strcmp(argv[1], "--musl")) {
        if (argc < 5) return 125;
        ld = read_image(argv[2], &ld_size);
        argc -= 2;
        argv += 2;
    }
    NGRoot *root = NULL;
    bool mounted = !ld && !strcmp(argv[1], "--root");
    if (mounted) {
        if (argc < 4) return 125;
        argc--;
        argv++;
    }
    uint8_t *data = read_image(argv[1], &n);
    if (mounted && ng_root_open(&root, data, n)) {
        fprintf(stderr, "invalid root image\n");
        free(data);
        return 125;
    }
    NGGuest *g = NULL;
    const char *const *args = (const char *const *)(argv + 2);
    const uint64_t budget = 10000000;
    NGStatus s;
    if (mounted) s = ng_load_root(&g, root, budget, argc - 2, args);
    else if (ld) s = ng_load_musl(&g, data, n, ld, ld_size, budget, argc - 2, args);
    else s = ng_load_program(&g, data, n, budget, argc - 2, args);
    free(ld);
    if (s != NG_RUNNING) {
        fprintf(stderr, "load error %d\n", (int)s);
        ng_root_close(root);
        free(data);
        return 125;
    }
    if (overlay_in) {
        size_t size;
        uint8_t *bytes = read_image(overlay_in, &size);
        int result = ng_overlay_import(g, bytes, size);
        free(bytes);
        if (result) {
            fprintf(stderr, "invalid overlay image\n");
            ng_free(g);
            ng_root_close(root);
            free(data);
            return 125;
        }
    }
    int trace = getenv("NG_TRACE") != NULL;
    const NGReport *r = ng_report(g);
    while (s == NG_RUNNING) {
        s = ng_run(g, trace ? 1 : 8192);
        if (trace && r->instruction == 0xd4000001)
            fprintf(stderr, "syscall %llu -> %lld\n", (unsigned long long)g->x[8],
                    (long long)g->x[0]);
    }
    fwrite(r->output, 1, r->output_size, stdout);
    fwrite(r->stderr_data, 1, r->stderr_size, stderr);
    if (trace || s != NG_EXITED) {
        fprintf(stderr, "status=%d steps=%llu pc=%llx op=%08x lr=%llx sp=%llx last_enosys=%u\n",
                (int)s, (unsigned long long)r->steps, (unsigned long long)r->pc,
                r->instruction, (unsigned long long)g->x[30], (unsigned long long)g->sp,
                r->last_unknown_syscall);
    }
    int code = s == NG_EXITED ? r->exit_code : 125;
    if (s == NG_EXITED && overlay_out && !save_overlay(g, overlay_out)) {
        fprintf(stderr, "cannot save overlay image\n");
        code = 125;
    }
    ng_free(g);
    ng_root_close(root);
    free(data);
    return code;
}
