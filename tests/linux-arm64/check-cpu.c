// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(test) do { \
    if (!(test)) { \
        fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #test); \
        exit(EXIT_FAILURE); \
    } \
} while (0)

static void step(NGGuest *g, uint32_t op) {
    uint64_t pc = g->report.pc;
    CHECK(ng_execute(g, op) == NG_RUNNING);
    CHECK(g->report.pc == pc + 4);
}

static void contexts(NGGuest *a, NGGuest *b) {
    a->x[3] = UINT64_C(0x1122334455667788);
    b->x[3] = UINT64_C(0x8877665544332211);
    a->x[4] = 0xa1234567;
    b->x[4] = 0x5fffffff;
    step(a, 0xd2800232); // movz x18, #17
    step(b, 0xd2800452); // movz x18, #34
    const uint32_t ops[] = {
        0xd51bd043, // msr tpidr_el0, x3
        0xd51b4204, // msr nzcv, x4
        0xd53bd045, // mrs x5, tpidr_el0
        0xd53b4206, // mrs x6, nzcv
    };
    for (size_t i = 0; i < sizeof ops / sizeof ops[0]; ++i) {
        step(a, ops[i]);
        step(b, ops[i]);
    }
    CHECK(a->x[18] == 17 && b->x[18] == 34);
    CHECK(a->x[5] == UINT64_C(0x1122334455667788));
    CHECK(b->x[5] == UINT64_C(0x8877665544332211));
    CHECK(a->x[6] == 0xa0000000 && b->x[6] == 0x50000000);
}

static void registers(NGGuest *g) {
    step(g, 0xd2fffff2); // movz x18, #0xffff, lsl #48
    CHECK(g->x[18] == UINT64_C(0xffff000000000000));
    step(g, 0x52a00252); // movz w18, #0x12, lsl #16
    CHECK(g->x[18] == 0x120000);

    g->sp = 0x4000;
    CHECK(ng_map_segment(g, g->sp, NULL, 0, NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    step(g, 0xd282469f); // movz xzr, #0x1234
    CHECK(g->sp == 0x4000);
    step(g, 0xf90007f2); // str x18, [sp, #8]
    step(g, 0xf94007ff); // ldr xzr, [sp, #8]
    CHECK(g->sp == 0x4000);
    step(g, 0xf94007e7); // ldr x7, [sp, #8]
    CHECK(g->x[7] == 0x120000);
    step(g, 0xf90007ff); // str xzr, [sp, #8]
    step(g, 0xf94007e7);
    CHECK(g->x[7] == 0);
}

static void arithmetic(NGGuest *g) {
    g->x[3] = UINT64_MAX;
    step(g, 0x2a0303e7); // mov w7, w3
    CHECK(g->x[7] == UINT32_MAX);
    step(g, 0x31000467); // adds w7, w3, #1
    CHECK(g->x[7] == 0 && g->nzcv == 0x60000000);
    g->x[3] = UINT64_C(1) << 63;
    step(g, 0xf1000467); // subs x7, x3, #1
    CHECK(g->x[7] == INT64_MAX && g->nzcv == 0x30000000);
    g->x[3] = 0;
    step(g, 0xf100047f); // cmp x3, #1
    CHECK(g->sp == 0x4000 && g->nzcv == 0x80000000);
    step(g, 0x914007ff); // add sp, sp, #1, lsl #12
    CHECK(g->sp == 0x5000 && g->nzcv == 0x80000000);
}

static void control_flow(NGGuest *g) {
    g->report.pc = 0x1000;
    step(g, 0x70ffffc7); // adr x7, #-5
    CHECK(g->x[7] == 0xffb);
    CHECK(ng_execute(g, 0x14000003) == NG_RUNNING); // b #12
    CHECK(g->report.pc == 0x1010);
    CHECK(ng_execute(g, 0x17fffffe) == NG_RUNNING); // b #-8
    CHECK(g->report.pc == 0x1008);
    g->x[7] = 0x2000;
    CHECK(ng_execute(g, 0xd61f00e0) == NG_RUNNING); // br x7
    CHECK(g->report.pc == 0x2000);
    g->x[3] = UINT64_C(1) << 32;
    CHECK(ng_execute(g, 0x34000043) == NG_RUNNING); // cbz w3, #8
    CHECK(g->report.pc == 0x2008);
    CHECK(ng_execute(g, 0xb5ffffc3) == NG_RUNNING); // cbnz x3, #-8
    CHECK(g->report.pc == 0x2000);
    step(g, 0xd503201f); // nop
    CHECK(ng_execute(g, 0) == NG_UNSUPPORTED_INSTRUCTION);
    CHECK(g->report.pc == 0x2004);
}

static void syscalls(NGGuest *g) {
    const uint32_t svc = 0xd4000001;
    uint8_t bytes[4096];
    for (size_t i = 0; i < sizeof bytes; ++i) bytes[i] = (uint8_t)i;
    CHECK(ng_map_segment(g, 0x8000, bytes, sizeof bytes, sizeof bytes, NG_R) == NG_RUNNING);
    g->x[8] = 64; // Linux AArch64 write
    g->x[0] = 9;
    g->x[1] = 0x8000;
    g->x[2] = 2;
    step(g, svc);
    CHECK(g->x[0] == (uint64_t)-9); // EBADF
    g->x[0] = 1;
    g->x[1] = 0x8fff;
    step(g, svc);
    CHECK(g->x[0] == (uint64_t)-14); // EFAULT across an unmapped page
    CHECK(g->report.output_size == 0);

    g->x[0] = 1;
    g->x[1] = 0x8000;
    g->x[2] = sizeof bytes - 1;
    step(g, svc);
    CHECK(g->x[0] == sizeof bytes - 1);
    g->x[0] = 1;
    g->x[2] = 2;
    step(g, svc);
    CHECK(g->x[0] == (uint64_t)-27); // EFBIG
    CHECK(g->report.output_size == sizeof bytes - 1);
    g->x[0] = 1;
    g->x[1] = 0x8fff;
    g->x[2] = 1;
    step(g, svc);
    CHECK(g->x[0] == 1 && g->report.output_size == sizeof bytes);
    CHECK(memcmp(g->report.output, bytes, sizeof bytes) == 0);

    g->x[8] = 999;
    step(g, svc);
    CHECK(g->x[0] == (uint64_t)-38); // ENOSYS
    CHECK(g->report.last_unknown_syscall == 999);
    uint64_t pc = g->report.pc;
    g->x[8] = 93;
    g->x[0] = 42;
    CHECK(ng_execute(g, svc) == NG_EXITED);
    CHECK(g->report.exit_code == 42 && g->report.pc == pc);
}

int main(void) {
    NGGuest *a = calloc(1, sizeof *a);
    NGGuest *b = calloc(1, sizeof *b);
    CHECK(a && b);
    contexts(a, b);
    registers(a);
    arithmetic(a);
    control_flow(a);
    syscalls(a);
    CHECK(b->report.output_size == 0 && b->report.status == NG_RUNNING);
    ng_free(a);
    ng_free(b);
    puts("PASS: ARM64 context isolation, registers, branches and Linux syscall results");
    return 0;
}
