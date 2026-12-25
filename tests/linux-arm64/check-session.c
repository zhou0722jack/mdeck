// SPDX-License-Identifier: GPL-3.0-or-later
#define _CRT_SECURE_NO_WARNINGS
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

static const char hello[] = "hello from linux-arm64\n";

static void expect_hello(NGGuest *g) {
    const NGReport *r = ng_report(g);
    assert(ng_run(g, 0) == NG_RUNNING && r->steps == 0);
    assert(ng_run(g, 5) == NG_RUNNING && r->steps == 5);
    assert(r->output_size == sizeof hello - 1);
    assert(!memcmp(ng_output(r), hello, r->output_size));
    assert(ng_run(g, 3) == NG_EXITED && r->exit_code == 42);
    ng_cancel(g);
    assert(ng_run(g, 20) == NG_EXITED && r->steps == 8);
}

static void malformed(uint8_t *image, size_t n) {
    NGGuest *g = NULL;
    assert(ng_load(&g, image, 63, 1) == NG_INVALID_ELF && !g);
    assert(ng_load(&g, image, 175, 1) == NG_INVALID_ELF && !g);
    assert(ng_load(&g, image, 0x2547, 1) == NG_BAD_SEGMENT && !g);
    static const struct {
        size_t offset;
        uint8_t replacement;
        NGStatus expected;
    } cases[] = {
        {0, 0, NG_INVALID_ELF}, {4, 1, NG_UNSUPPORTED_ELF},
        {16, 3, NG_UNSUPPORTED_ELF}, {18, 62, NG_UNSUPPORTED_ELF},
        {24, 1, NG_BAD_ENTRY}, {25, 0x10, NG_BAD_ENTRY},
        {39, 0xff, NG_INVALID_ELF}, {56, 0, NG_INVALID_ELF},
        {64, 3, NG_UNSUPPORTED_ELF}, {120, 2, NG_UNSUPPORTED_ELF},
        {68, 7, NG_BAD_SEGMENT}, {72, 1, NG_BAD_SEGMENT},
        {87, 0xff, NG_BAD_SEGMENT}, {103, 0xff, NG_BAD_SEGMENT},
        {111, 0xff, NG_BAD_SEGMENT}, {112, 3, NG_BAD_SEGMENT},
        {137, 5, NG_BAD_SEGMENT}, // RW on an already mapped page
    };
    for (size_t i = 0; i < sizeof cases / sizeof cases[0]; ++i) {
        uint8_t *p = image + cases[i].offset;
        uint8_t orig = *p;
        *p = cases[i].replacement;
        assert(ng_load(&g, image, n, 10) == cases[i].expected && !g);
        *p = orig;
    }
    // The fixture's first instruction is at file offset 0x1000.
    memset(image + 0x1000, 0, 4);
    assert(ng_load(&g, image, n, 10) == NG_RUNNING);
    assert(ng_run(g, 10) == NG_UNSUPPORTED_INSTRUCTION);
    assert(ng_report(g)->pc == 0x960000 && ng_report(g)->steps == 1);
    ng_free(g);
}

static void linked_fixture(const char *path, int index) {
    uint8_t buffer[65537];
    uint8_t *image = buffer + 1; // the parser cannot rely on natural alignment
    FILE *f = fopen(path, "rb");
    assert(f);
    size_t n = fread(image, 1, sizeof buffer - 1, f);
    assert(n >= 0x2548 && feof(f) && !ferror(f));
    fclose(f);
    NGGuest *g = NULL;
    assert(ng_load(&g, image, n, 64) == NG_RUNNING);
    NGGuest *built_in = NULL;
    assert(ng_load_sample(&built_in, (NGSample)(index - 1), 64) == NG_RUNNING);
    assert(ng_report(built_in)->pc == ng_report(g)->pc);
    if (index == 1) malformed(image, n);
    memset(image, 0, n);
    const NGReport *r = ng_report(g);
    switch (index) {
        case 1:
            expect_hello(g);
            fwrite(ng_output(r), 1, r->output_size, stdout);
            printf("PASS: linked ELF exited %d in %llu steps\n", r->exit_code,
                   (unsigned long long)r->steps);
            break;
        case 2:
            assert(ng_run(g, 63) == NG_RUNNING);
            assert(ng_run(g, 20) == NG_STEP_LIMIT && r->steps == 64);
            assert(ng_run(g, 1) == NG_STEP_LIMIT && r->steps == 64);
            break;
        case 3: assert(ng_run(g, 64) == NG_DATA_FAULT); break;
        case 4: assert(ng_run(g, 64) == NG_FETCH_FAULT && r->pc == 0x962540); break;
        case 5: assert(ng_run(g, 64) == NG_EXITED && r->exit_code == 242 && !r->output_size); break;
        case 6:
            assert(ng_run(g, 64) == NG_EXITED && r->exit_code == 218);
            assert(r->last_unknown_syscall == 999);
            break;
        case 7:
            assert(ng_run(g, 64) == NG_EXITED && r->exit_code == 42);
            assert(g->tpidr == 42 && g->x[18] == 42 && g->x[5] == 0xa0000000);
            break;
        case 8: {
            static const char expected[] = "p3 ipc ok\n";
            while (ng_run(g, 16) == NG_RUNNING) {}
            assert(r->status == NG_EXITED && r->exit_code == 0 && !g->children);
            assert(!r->stderr_size && r->output_size == sizeof expected - 1);
            assert(!memcmp(ng_output(r), expected, r->output_size));
            break;
        }
        default: assert(0);
    }
    assert(ng_run(built_in, 64) == r->status);
    const NGReport *sample = ng_report(built_in);
    assert(sample->exit_code == r->exit_code && sample->steps == r->steps);
    assert(sample->output_size == r->output_size);
    assert(!memcmp(sample->output, r->output, r->output_size));
    ng_free(built_in);
    ng_free(g);
}

int main(int argc, char **argv) {
    assert(argc == 9);
    for (int i = 1; i < argc; ++i) linked_fixture(argv[i], i);
    for (int i = 0; i < 20; ++i) {
        NGGuest *g = NULL;
        assert(ng_load_sample(&g, NG_HELLO, 8) == NG_RUNNING);
        expect_hello(g);
        ng_free(g);
    }
    NGGuest *g = NULL;
    assert(ng_load_sample(&g, (NGSample)99, 64) == NG_BAD_ENTRY && !g);
    assert(ng_load_sample(&g, NG_P35_IO, 4096) == NG_RUNNING);
    while (ng_run(g, 16) == NG_RUNNING) {}
    const NGReport *io = ng_report(g);
    const char expected[] = "p35: fd transfer, mapped file and timeout ok\n";
    assert(io->status == NG_EXITED && !io->exit_code && !io->stderr_size);
    assert(io->output_size == sizeof expected - 1 && !memcmp(io->output, expected, sizeof expected - 1));
    ng_free(g);
    assert(ng_load_sample(&g, NG_HELLO, 64) == NG_RUNNING);
    assert(ng_run(g, 2) == NG_RUNNING);
    ng_cancel(g);
    assert(ng_run(g, 1) == NG_CANCELLED && ng_report(g)->steps == 2);
    ng_free(g);
    puts("PASS: 8 assembly entries, P3.5 I/O ELF, malformed images, cancellation and 20 Debug sample sessions");
    return 0;
}
