// SPDX-License-Identifier: GPL-3.0-or-later
#define _CRT_SECURE_NO_WARNINGS
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint64_t pop_word(const NGGuest *g, uint64_t *cursor) {
    uint64_t word;
    assert(ng_read(g, *cursor, &word, sizeof word, NG_R));
    *cursor += 8;
    return word;
}

static void check_string(const NGGuest *g, uint64_t addr, const char *text) {
    char buffer[128];
    assert(strlen(text) < sizeof buffer);
    assert(ng_read(g, addr, buffer, strlen(text) + 1, NG_R));
    assert(!strcmp(buffer, text));
}

static void stack(const NGGuest *g, const uint8_t *elf) {
    uint64_t cursor = g->sp;
    assert(!(cursor & 15) && g->brk_base == 0x963000 && g->brk_current == g->brk_base);
    assert(!strcmp(g->task_name, "hello"));
    assert(pop_word(g, &cursor) == 2);
    check_string(g, pop_word(g, &cursor), "/bin/hello");
    check_string(g, pop_word(g, &cursor), "test");
    assert(!pop_word(g, &cursor));
    check_string(g, pop_word(g, &cursor), "PATH=/bin:/usr/bin");
    check_string(g, pop_word(g, &cursor), "HOME=/home");
    check_string(g, pop_word(g, &cursor), "LANG=C");
    check_string(g, pop_word(g, &cursor), "TZ=UTC0");
    assert(!pop_word(g, &cursor));

    uint64_t aux[32] = {0};
    for (;;) {
        uint64_t type = pop_word(g, &cursor);
        assert(type < 32);
        aux[type] = pop_word(g, &cursor);
        if (!type) break;
    }
    assert(!aux[0] && aux[3] == g->phdr && aux[4] == 56 && aux[5] == 2);
    assert(aux[6] == 4096 && aux[7] == 0 && aux[9] == 0x960000);
    assert(aux[11] == 1000 && aux[12] == 1000 && aux[13] == 1000 && aux[14] == 1000);
    check_string(g, aux[15], "aarch64");
    check_string(g, aux[31], "/bin/hello");
    uint8_t tmp[112];
    assert(ng_read(g, aux[25], tmp, 16, NG_R));
    assert(ng_read(g, aux[3], tmp, sizeof tmp, NG_R));
    assert(!memcmp(tmp, elf + 64, sizeof tmp));
    assert(!ng_read(g, g->sp, tmp, 4, NG_X));
}

int main(int argc, char **argv) {
    assert(argc > 1);
    uint8_t image[65536];
    FILE *fp = fopen(argv[1], "rb");
    assert(fp);
    size_t size = fread(image, 1, sizeof image, fp);
    assert(feof(fp) && !ferror(fp));
    fclose(fp);
    NGGuest *g = NULL;
    char arg[] = "test";
    const char *args[] = {"/bin/hello", arg};
    assert(ng_load_program(&g, image, size, 20, 0, args) == NG_BAD_STARTUP && !g);
    assert(ng_load_program(&g, image, size, 20, 129, args) == NG_BAD_STARTUP && !g);
    assert(ng_load_musl(&g, image, size, image, size, 20, 2, args) == NG_UNSUPPORTED_ELF && !g);
    assert(ng_load_program(&g, image, size, 20, 2, args) == NG_RUNNING);
    arg[0] = 'X';
    stack(g, image);
    assert(ng_run(g, 20) == NG_EXITED && ng_report(g)->exit_code == 42);
    ng_free(g);
    static char huge[131073];
    memset(huge, 'a', sizeof huge - 1);
    args[1] = huge;
    assert(ng_load_program(&g, image, size, 20, 2, args) == NG_BAD_STARTUP && !g);
    puts("PASS: startup arguments, private environment, auxv, fallback PHDR and stack bounds");
    return 0;
}
