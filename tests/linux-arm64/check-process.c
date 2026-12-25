// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { CODE = 0x1000, DATA = 0x3000 };

static NGGuest *session(const uint32_t *code, size_t length) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g);
    g->report.pc = CODE;
    g->pid = g->tid = 1;
    g->step_limit = 100;
    assert(ng_map_segment(g, CODE, (const uint8_t *)code, length, length, NG_R | NG_X) == NG_RUNNING);
    assert(ng_map_segment(g, DATA, NULL, 0, NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    g->x[0] = 17;
    g->x[8] = 220;
    return g;
}

static uint32_t word(const NGGuest *g, uint64_t addr) {
    uint32_t result;
    assert(ng_read(g, addr, &result, sizeof result, NG_R));
    return result;
}

static void fork_and_wait(uint32_t flags) {
    const uint32_t code[] = {
        0xd4000001, 0xb5000280,             // clone; cbnz x0, parent
        0xd2801588, 0xd4000001, 0xb9000260, // getpid; str w0,[x19]
        0xd28015a8, 0xd4000001, 0xb9000660, // getppid; str w0,[x19,#4]
        0xb94002b6, 0xb9000a76,             // ldr w22,[x21]; str w22,[x19,#8]
        0xd2800020, 0xaa1303e1, 0xd2800182, 0xd2800808, 0xd4000001, // write(1,x19,12)
        0xd2800020, 0xd2800728, 0xd4000001, // close(1)
        0xd2800540, 0xd2800ba8, 0xd4000001, // exit(42)
        0xd2802088, 0xaa1303e1, 0xd2800002, 0xd2800003, 0xd4000001, // parent: wait4(pid,x19,0,0)
        0xd2800ba8, 0xd4000001              // exit(wait_result)
    };
    NGGuest *g = session(code, sizeof code);
    g->x[0] = flags;
    g->x[2] = DATA + 16;
    g->x[4] = g->x[21] = DATA + 20;
    g->x[19] = DATA;
    g->report.output[0] = 'A';
    g->report.output_size = 1;
    assert(ng_run(g, 1) == NG_RUNNING && g->x[0] == 2 && g->children);
    uint32_t stored = flags == 0x4111 ? 0 : 2;
    assert(word(g, DATA + 16) == stored && !word(g, DATA + 20));
    assert(ng_run(g, 20) == NG_RUNNING && g->report.steps == 21);
    assert(g->report.pc == CODE + 4 && ng_fs_output(g, 1));
    assert(!word(g, DATA) && !word(g, DATA + 4) && !word(g, DATA + 8));
    const uint32_t ids[] = {2, 1, stored};
    assert(g->report.output_size == 13 && g->report.output[0] == 'A');
    assert(!memcmp(g->report.output + 1, ids, sizeof ids));
    assert(ng_run(g, 8) == NG_EXITED && g->report.exit_code == 2);
    assert(!g->children && word(g, DATA) == (42 << 8));
    assert(g->report.steps == 29 && g->pid == 1);
    ng_free(g);
}

static int64_t call(NGGuest *g, uint32_t nr, uint64_t a, uint64_t b, uint64_t c, uint64_t d) {
    uint64_t pc = g->report.pc;
    g->x[0] = a;
    g->x[1] = b;
    g->x[2] = c;
    g->x[3] = d;
    assert(ng_process_call(g, nr) == NG_RUNNING && pc == g->report.pc);
    return (int64_t)g->x[0];
}

static void errors(void) {
    const uint32_t trap[] = {0xd4000001, 0xd61f0000}; // child: br x0 -> unmapped address 0
    NGGuest *g = session(trap, sizeof trap);
    assert(call(g, 260, -1, 0, 0, 0) == -10);
    assert(call(g, 220, 0x111, 0, 0, 0) == -22); // CLONE_VM
    assert(call(g, 220, 0x4511, 0, 0, 0) == -22); // vfork + CLONE_FILES
    assert(call(g, 220, 17, DATA + 1, 0, 0) == -22);
    assert(call(g, 220, 0x100011, 0, CODE, 0) == -14 && !g->children);
    assert(call(g, 220, 0x1100011, 0, DATA, 0) == -14 && !word(g, DATA));
    g->fork_depth = 1;
    assert(call(g, 220, 17, 0, 0, 0) == -11);
    g->fork_depth = 0;
    assert(call(g, 220, 17, 0, 0, 0) == 2);
    assert(call(g, 220, 17, 0, 0, 0) == -11);
    assert(call(g, 260, -1, 0, 1, 0) == 0); // WNOHANG
    assert(ng_run(g, 2) == NG_RUNNING && !ng_process_tick(g));
    assert(call(g, 260, 3, 0, 0, 0) == -10);
    assert(call(g, 260, 2, 0, 64, 0) == -22);
    assert(call(g, 260, 2, CODE, 0, 0) == -14);
    assert(call(g, 260, 2, DATA, 0, CODE) == -14);
    assert(call(g, 260, -1, DATA, 0, DATA + 8) == 2);
    assert(word(g, DATA) == 11 && word(g, DATA + 16) == 1);
    assert(call(g, 260, 2, DATA, 0, 0) == -10);
    assert(call(g, 220, 17, 0, 0, 0) == 3);
    assert(ng_run(g, 2) == NG_RUNNING);
    assert(call(g, 260, 3, DATA, 0, 0) == 3);
    ng_free(g);
}

static void budget(void) {
    const uint32_t loop[] = {0xd4000001, 0x14000000};
    NGGuest *g = session(loop, sizeof loop);
    assert(ng_run(g, 101) == NG_STEP_LIMIT && g->report.steps == 100 && g->children);
    ng_free(g);
    g = session(loop, sizeof loop);
    assert(ng_run(g, 10) == NG_RUNNING && g->children);
    ng_cancel(g);
    assert(ng_run(g, 1) == NG_CANCELLED && g->report.steps == 10);
    ng_free(g);
}

static void guest_offsets(void) {
    const uint32_t code[] = {
        0xd4000001,                         // clone
        0xd2800060, 0xaa1303e1, 0xd2800082, // read(3,x19,4)
        0xd28007e8, 0xd4000001,
        0xd2800060, 0xd2800728, 0xd4000001, // close(3)
        0xd2800000, 0xd2800ba8, 0xd4000001  // exit(0)
    };
    NGGuest *g = session(code, sizeof code);
    const char path[] = "/etc/os-release";
    assert(ng_write(g, DATA, path, sizeof path));
    g->x[0] = (uint64_t)-100;
    g->x[1] = DATA;
    assert(ng_fs_call(g, 56) == 3);
    g->x[19] = DATA + 32;
    assert(call(g, 220, 17, 0, 0, 0) == 2);
    assert(ng_run(g, 11) == NG_RUNNING);
    assert(call(g, 260, -1, 0, 0, 0) == 2);
    assert(!word(g, DATA + 32)); // child read was isolated
    g->x[0] = 3;
    g->x[1] = DATA + 32;
    g->x[2] = 1;
    assert(ng_fs_call(g, 63) == 1);
    assert(word(g, DATA + 32) == '='); // shared open-file offset advanced past NAME
    ng_free(g);
}

int main(void) {
    fork_and_wait(0x01300011); // SIGCHLD | PARENT_SETTID | CHILD_CLEARTID | CHILD_SETTID
    fork_and_wait(0x4111); // CLONE_VM | CLONE_VFORK | SIGCHLD
    errors();
    budget();
    guest_offsets();
    puts("PASS: guest clone, PID and TID, memory isolation, wait4, child faults and shared step budget");
    return 0;
}
