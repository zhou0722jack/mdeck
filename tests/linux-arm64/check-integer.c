// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <stdio.h>
#include <stdlib.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #expr); \
    exit(EXIT_FAILURE); \
} } while (0)

static uint64_t run(NGGuest *g, uint32_t word, uint64_t a, uint64_t b) {
    g->x[1] = a;
    g->x[2] = b;
    CHECK(ng_integer(g, word) == NG_RUNNING);
    CHECK(g->report.pc == 0x6ffc);
    return g->x[3];
}

static void immediates(NGGuest *g) {
    CHECK(run(g, 0xb0000003, 0, 0) == 0x7000); // ADRP +4096
    CHECK(run(g, 0xf0ffffe3, 0, 0) == 0x5000); // ADRP -4096
    CHECK(run(g, 0x12a00023, 0, 0) == 0xfffeffff); // MOVN W
    CHECK(run(g, 0xf2f95743, 0, 0) == UINT64_C(0xcaba0000fffeffff)); // MOVK X
    CHECK(run(g, 0x93c21023, 7, 0x1234) == UINT64_C(0x7000000000000123)); // EXTR
    g->x[3] = 0x1234;
    CHECK(run(g, 0xb37c1c23, 0xe7, 0) == 0x1e74); // BFI
    g->x[3] = 0x12345678;
    CHECK(run(g, 0xb3485c23, 0x987654, 0) == 0x12349876); // BFXIL
    CHECK(run(g, 0x9370fc23, UINT64_C(0xfffe000000000000), 0) == UINT64_MAX - 1); // ASR
    CHECK(run(g, 0x13181c23, 0x1380, 0) == 0xffff8000); // SBFIZ
    CHECK(run(g, 0xd34cbc23, UINT64_MAX, 0) == UINT64_C(0xfffffffff)); // UBFX
    CHECK(run(g, 0x53103c23, 0x12345678, 0) == 0x56780000); // LSL W
    CHECK(run(g, 0xb2010023, 1, 0) == UINT64_C(0x8000000080000001)); // ORR
    CHECK(run(g, 0x3200e423, 8, 0) == 0x3333333b);
    CHECK(run(g, 0xb20aa7e3, 0, 0) == UINT64_C(0xffc0ffc0ffc0ffc0));
    run(g, 0x927cec3f, 0x123f, 0); // AND SP
    CHECK(g->sp == 0x1230);
    CHECK(run(g, 0xf2400023, 4, 0) == 0 && g->nzcv == 0x40000000); // ANDS
    CHECK(ng_integer(g, 0x3200fc23) == NG_UNSUPPORTED_INSTRUCTION); // all-ones logical immediate
    CHECK(ng_integer(g, 0x52c00023) == NG_UNSUPPORTED_INSTRUCTION); // invalid W shift
    CHECK(ng_integer(g, 0xd3000023) == NG_UNSUPPORTED_INSTRUCTION); // N != sf
}

static void conditions(NGGuest *g) {
    CHECK(run(g, 0x8b021c23, 3, 2) == 259); // ADD shifted
    CHECK(run(g, 0x4b420c23, 2, 24) == UINT32_MAX); // SUB W
    CHECK(run(g, 0xab22c423, 2, 0xffffffff) == 0 && g->nzcv == 0x60000000); // ADDS SXTW
    g->sp = 0x800;
    run(g, 0xcb2263ff, 0, 0x100); // SUB SP
    CHECK(g->sp == 0x700);
    g->nzcv = 0x20000000;
    CHECK(run(g, 0x3a020023, 0x7fffffff, 0) == 0x80000000 && g->nzcv == 0x90000000); // ADCS
    CHECK(run(g, 0xfa020023, 0, 0) == UINT64_MAX && g->nzcv == 0x80000000); // SBCS
    CHECK(run(g, 0xda822423, 3, 5) == UINT64_MAX - 4); // CSNEG HS
    CHECK(run(g, 0x1a82c423, 3, 5) == 6); // CSINC GT
    CHECK(run(g, 0xda820023, 3, 5) == ~UINT64_C(5)); // CSINV EQ
    run(g, 0xfa42d025, 4, 4); // CCMP LE
    CHECK(g->nzcv == 0x60000000);
    run(g, 0x3a421823, 1, 0); // CCMN NE, false case
    CHECK(g->nzcv == 0x30000000);
    run(g, 0x3a421823, 0xfffffffe, 0); // CCMN NE, true case
    CHECK(g->nzcv == 0x60000000);
}

static void register_ops(NGGuest *g) {
    CHECK(run(g, 0x6ae24423, UINT64_MAX, 1) == 0xffff7fff); // BICS ROR
    CHECK(run(g, 0xca828423, 5, UINT64_MAX) == ~UINT64_C(5)); // EOR ASR
    CHECK(run(g, 0x1ac22c23, 1, 33) == 0x80000000); // RORV W
    CHECK(run(g, 0x9ac22823, UINT64_C(1) << 63, 127) == UINT64_MAX); // ASRV X
    CHECK(run(g, 0xdac00023, 1, 0) == UINT64_C(1) << 63); // RBIT
    CHECK(run(g, 0x5ac00423, 0x12345678, 0) == 0x34127856); // REV16
    CHECK(run(g, 0xdac00823, UINT64_C(0x1122334455667788), 0) == UINT64_C(0x4433221188776655));
    CHECK(run(g, 0xdac00c23, 1, 0) == UINT64_C(1) << 56); // REV
    CHECK(run(g, 0x5ac01023, UINT64_C(1) << 40, 0) == 32); // CLZ W
    CHECK(run(g, 0xdac01423, UINT64_MAX, 0) == 63); // CLS
    CHECK(run(g, 0x9bc27c23, UINT64_MAX, UINT64_MAX) == UINT64_MAX - 1); // UMULH
    CHECK(run(g, 0x9b427c23, UINT64_MAX, 2) == UINT64_MAX); // SMULH
    g->x[4] = 2;
    CHECK(run(g, 0x9ba21023, UINT64_MAX, 2) == UINT64_C(0x200000000)); // UMADDL
    CHECK(run(g, 0x9b221023, UINT32_MAX, 2) == 0); // SMADDL
    CHECK(run(g, 0x9b029023, 3, 2) == UINT64_MAX - 3); // MSUB
    CHECK(run(g, 0x9ac20c23, UINT64_MAX - 8, 2) == UINT64_MAX - 3); // SDIV
    CHECK(run(g, 0x9ac20c23, UINT64_C(1) << 63, UINT64_MAX) == UINT64_C(1) << 63);
    CHECK(run(g, 0x1ac20823, UINT64_MAX, 0) == 0); // UDIV by zero
}

int main(void) {
    NGGuest *g = calloc(1, sizeof *g);
    CHECK(g);
    g->report.pc = 0x6ffc;
    immediates(g);
    conditions(g);
    register_ops(g);
    free(g);
    puts("PASS: AArch64 integer immediates, bitfields, flags, shifts, multiply and divide");
    return 0;
}
