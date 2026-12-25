// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static int64_t call(NGGuest *g, uint32_t nr, uint64_t a, uint64_t b, uint64_t c, uint64_t d) {
    g->x[0] = a;
    g->x[1] = b;
    g->x[2] = c;
    g->x[3] = d;
    g->x[8] = nr;
    assert(ng_syscall(g) == NG_RUNNING);
    return (int64_t)g->x[0];
}

static void capture(NGGuest *g) {
    const uint64_t msg = 0x1800, vec = 0x1ff8;
    assert(ng_write(g, msg, "linux-arm64", 11));
    uint64_t iov[] = {msg, 5, UINT64_MAX, 0, msg + 5, 6};
    assert(ng_write(g, vec, iov, sizeof iov));
    assert(call(g, 66, 1, vec, 3, 0) == 11);
    assert(g->report.output_size == 11 && !memcmp(g->report.output, "linux-arm64", 11));
    assert(call(g, 64, 2, msg + 5, 6, 0) == 6);
    assert(call(g, 66, 2, vec, 1, 0) == 5);
    assert(g->report.stderr_size == 11 && !memcmp(g->report.stderr_data, "-arm64linux", 11));
    iov[4] = 0x2fff; // Successful first vector, fault in the last.
    assert(ng_write(g, vec, iov, sizeof iov));
    assert(call(g, 66, 1, vec, 3, 0) == -14);
    assert(call(g, 66, 1, UINT64_MAX, 1, 0) == -14);
    assert(call(g, 66, 1, UINT64_MAX, 0, 0) == 0);
    assert(call(g, 66, 1, vec, 1025, 0) == -22);
    assert(call(g, 64, 1, msg, UINT64_MAX, 0) == -27);
    assert(call(g, 64, 0, msg, 4, 0) == -9);
    assert(call(g, 57, 2, 0, 0, 0) == 0);
    assert(call(g, 64, 2, msg, 1, 0) == -9);
    assert(ng_write(g, 0x1700, "/etc/os-release", sizeof "/etc/os-release"));
    assert(call(g, 56, (uint64_t)-100, 0x1700, 0, 0) == 2);
    assert(call(g, 66, 2, vec, 1, 0) == -9);
    assert(g->report.output_size == 11 && g->report.stderr_size == 11);
}

static void identity(NGGuest *g) {
    char uts[6][65];
    assert(call(g, 160, 0x1fff, 0, 0, 0) == 0);
    assert(ng_read(g, 0x1fff, uts, sizeof uts, NG_R));
    assert(!strcmp(uts[0], "Linux") && !strcmp(uts[4], "aarch64"));
    assert(call(g, 160, 0x2fff, 0, 0, 0) == -14);
    memcpy(g->task_name, "busybox", 8);
    char name[16];
    assert(call(g, 167, 16, 0x1200, 0, 0) == 0);
    assert(ng_read(g, 0x1200, name, sizeof name, NG_R) && !strcmp(name, "busybox"));
    assert(call(g, 167, 16, 0x2fff, 0, 0) == -14);
    assert(call(g, 167, 99, 0x1200, 0, 0) == -22);
    assert(call(g, 172, 0, 0, 0, 0) == 1 && call(g, 178, 0, 0, 0, 0) == 1);
    assert(call(g, 173, 0, 0, 0, 0) == 0);
    for (int i = 144; i <= 146; i += 2) {
        assert(call(g, i, 1000, 0, 0, 0) == 0);
        assert(call(g, i, 0, 0, 0, 0) == -1);
        assert(call(g, i, UINT32_MAX, 0, 0, 0) == -22);
    }
    for (int i = 174; i <= 177; ++i) assert(call(g, i, 0, 0, 0, 0) == 1000);
    assert(call(g, 158, 0, 0, 0, 0) == 0);
    assert(call(g, 158, UINT64_MAX, 0, 0, 0) == -22);
}

static void time_and_limits(NGGuest *g) {
    const uint64_t addr = 0x1200;
    uint64_t pair[2];
    g->report.steps = 2000001;
    assert(call(g, 113, 1, addr, 0, 0) == 0);
    assert(ng_read(g, addr, pair, sizeof pair, NG_R) && pair[0] == 2 && pair[1] == 1000);
    assert(call(g, 114, 0, addr, 0, 0) == 0);
    assert(ng_read(g, addr, pair, sizeof pair, NG_R) && pair[0] == 0 && pair[1] == 1000);
    assert(call(g, 113, 1, 0, 0, 0) == -14);
    assert(call(g, 113, 99, addr, 0, 0) == -22);
    assert(call(g, 169, addr, addr + 16, 0, 0) == 0);
    assert(ng_read(g, addr, pair, sizeof pair, NG_R) && pair[0] == 1704067202 && pair[1] == 1);
    assert(call(g, 261, 0, 3, 0, addr) == 0);
    assert(ng_read(g, addr, pair, sizeof pair, NG_R) && pair[0] == 1048576 && pair[1] == pair[0]);
    assert(call(g, 261, 1, 3, addr, 0) == -1);
    assert(call(g, 261, 7, 3, 0, addr) == -3);
    assert(call(g, 163, 7, addr, 0, 0) == 0);
    assert(ng_read(g, addr, pair, sizeof pair, NG_R) && pair[0] == 64 && pair[1] == 64);
    assert(call(g, 163, 9, addr, 0, 0) == 0);
    assert(ng_read(g, addr, pair, sizeof pair, NG_R) && pair[0] == NG_PAGE_COUNT * NG_PAGE_SIZE);
}

static void signal_state(NGGuest *g) {
    const uint64_t addr = 0x1a00;
    uint64_t blocked = UINT64_MAX, old;
    assert(ng_write(g, addr, &blocked, 8));
    assert(call(g, 135, 2, addr, addr, 8) == 0);
    assert(ng_read(g, addr, &old, 8, NG_R) && !old);
    assert(g->sigmask == ~(UINT64_C(0x40100)));
    assert(call(g, 135, 2, addr, 0, 7) == -22);
    assert(call(g, 135, 2, addr, 0, 8) == 0 && !g->sigmask);
    uint64_t action[4] = {1, 2, 3, 4}, copied[4];
    assert(ng_write(g, addr, action, sizeof action));
    assert(call(g, 134, 9, addr, 0, 8) == -22);
    assert(call(g, 134, 10, addr, 0, 8) == 0);
    assert(call(g, 134, 10, 0, addr + 32, 8) == 0);
    assert(ng_read(g, addr + 32, copied, sizeof copied, NG_R));
    assert(!memcmp(action, copied, sizeof action));
}

int main(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g && ng_map_segment(g, 0x1000, NULL, 0, 8192, NG_R | NG_W) == NG_RUNNING);
    capture(g);
    identity(g);
    time_and_limits(g);
    signal_state(g);
    assert(call(g, 999, 0, 0, 0, 0) == -38 && g->report.last_unknown_syscall == 999);
    uint64_t tid = UINT64_MAX;
    assert(ng_write(g, 0x1600, &tid, sizeof tid));
    assert(call(g, 96, 0x1600, 0, 0, 0) == 1);
    g->x[0] = 258;
    g->x[8] = 94;
    assert(ng_syscall(g) == NG_EXITED && g->report.exit_code == 2);
    assert(ng_read(g, 0x1600, &tid, sizeof tid, NG_R) && tid == UINT64_C(0xffffffff00000000));
    ng_fs_destroy(g);
    ng_free_pages(g);
    free(g);
    puts("PASS: ARM64 identity, virtual clocks, rlimits, guest TID, writev and stderr");
    return 0;
}
