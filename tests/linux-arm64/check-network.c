// SPDX-License-Identifier: GPL-3.0-or-later
#include "GuestNetwork.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

enum { ADDR = 4096, SIZE = ADDR + 32, DATA = ADDR + 64, RESULT = DATA + 512,
       NONBLOCK = 0x800, CLOEXEC = 0x80000 };

static int64_t call(NGGuest *g, unsigned nr, uint64_t a, uint64_t b, uint64_t c,
                    uint64_t d, uint64_t e, uint64_t f) {
    g->x[8] = nr;
    g->x[0] = a; g->x[1] = b; g->x[2] = c;
    g->x[3] = d; g->x[4] = e; g->x[5] = f;
    assert(ng_syscall(g) == NG_RUNNING && !g->retry);
    return (int64_t)g->x[0];
}

static void address(NGGuest *g, unsigned ip, unsigned port) {
    uint8_t bytes[16] = {2, 0, (uint8_t)(port >> 8), (uint8_t)port, 127, 0, 0, (uint8_t)ip};
    uint32_t len = 16;
    assert(ng_write(g, ADDR, bytes, sizeof bytes));
    assert(ng_write(g, SIZE, &len, sizeof len));
}

static void ephemeral(NGGuest *g, int fd) {
    address(g, 1, 0);
    assert(!call(g, 200, fd, ADDR, 16, 0, 0, 0));
    assert(!call(g, 204, fd, ADDR, SIZE, 0, 0, 0));
    uint8_t a[16];
    assert(ng_read(g, ADDR, a, 16, NG_R));
    assert(a[0] == 2 && (a[2] || a[3]) && a[4] == 127 && a[7] == 1);
}

static NGGuest *session(void) {
    NGGuest *g = calloc(1, sizeof *g);
    assert(g && ng_map_segment(g, ADDR, NULL, 0, NG_PAGE_SIZE, NG_R | NG_W) == NG_RUNNING);
    assert(call(g, 198, 2, 1, 6, 0, 0, 0) == -13);
    ng_net_enable_loopback(g);
    return g;
}

static int64_t receive(NGGuest *g, int fd, bool named) {
    int64_t n = -11;
    for (unsigned i = 0; i < 50000 && n == -11; i++)
        n = call(g, 207, fd, RESULT, 512, 0x40, named ? ADDR : 0, SIZE);
    return n;
}

static void tcp(void) {
    NGGuest *g = session();
    assert(call(g, 198, 2, NONBLOCK | 1, 6, 0, 0, 0) == 3);
    assert(call(g, 198, 2, 1, 0, 0, 0, 0) == 4);
    address(g, 1, 0);
    uint8_t other = 192;
    assert(ng_write(g, ADDR + 4, &other, 1));
    assert(call(g, 203, 4, ADDR, 16, 0, 0, 0) == -13);
    assert(call(g, 200, 3, ADDR, 16, 0, 0, 0) == -13);
    ephemeral(g, 3);
    assert(!call(g, 201, 3, 1, 0, 0, 0, 0));
    assert(call(g, 202, 3, 0, 0, 0, 0, 0) == -11);
    assert(!call(g, 203, 4, ADDR, 16, 0, 0, 0));
    int64_t fd = -11;
    for (unsigned i = 0; i < 50000 && fd == -11; i++)
        fd = call(g, 242, 3, ADDR, SIZE, CLOEXEC | NONBLOCK, 0, 0);
    assert(fd == 5);
    assert(call(g, 23, 4, 0, 0, 0, 0, 0) == 6);
    assert(!call(g, 57, 4, 0, 0, 0, 0, 0));
    assert(ng_write(g, DATA, "localhost", 9));
    assert(call(g, 64, 6, DATA, 9, 0, 0, 0) == 9);
    assert(receive(g, 5, false) == 9);
    char text[9];
    assert(ng_read(g, RESULT, text, 9, NG_R) && !memcmp(text, "localhost", 9));
    assert(!call(g, 210, 6, 1, 0, 0, 0, 0));
    assert(receive(g, 5, false) == 0);
    ng_fs_exec(g);
    assert(!ng_fs_open(g, 5) && ng_fs_open(g, 6));
    ng_free(g);
}

static void udp(void) {
    NGGuest *g = session();
    assert(call(g, 198, 2, 2, 17, 0, 0, 0) == 3);
    assert(call(g, 198, 2, 2, 0, 0, 0, 0) == 4);
    ephemeral(g, 3);
    assert(ng_write(g, DATA, "test", 4));
    assert(call(g, 206, 4, DATA, 4, 0, ADDR, 16) == 4);
    assert(receive(g, 3, true) == 4);
    assert(call(g, 206, 3, RESULT, 4, 0, ADDR, 16) == 4);
    assert(receive(g, 4, false) == 4);
    char text[4];
    assert(ng_read(g, RESULT, text, 4, NG_R) && !memcmp(text, "test", 4));
    ng_free(g);
}

static void dns(void) {
    NGGuest *g = session();
    assert(call(g, 198, 2, 2, 0, 0, 0, 0) == 3);
    address(g, 53, 53);
    assert(!call(g, 203, 3, ADDR, 16, 0, 0, 0));
    uint8_t query[] = {4, 2, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0,
                       9, 'l','o','c','a','l','h','o','s','t', 0, 0, 1, 0, 1};
    for (int i = 0; i < 3; ++i) {
        if (i == 1) query[24] = 28;
        if (i == 2) query[13] = 'x';
        assert(ng_write(g, DATA, query, sizeof query));
        assert(call(g, 64, 3, DATA, sizeof query, 0, 0, 0) == sizeof query);
        int64_t n = receive(g, 3, true);
        assert(n == (i == 0 ? 43 : i == 1 ? 55 : 27));
        uint8_t answer[55];
        assert(ng_read(g, RESULT, answer, (size_t)n, NG_R));
        assert(answer[0] == 4 && answer[1] == 2 && answer[2] & 0x80);
        if (i == 2) assert(answer[3] == 3 && answer[7] == 0);
        else assert(answer[7] == 1 && answer[n - 1] == 1 && answer[39] == (i ? 0 : 127));
    }
    assert(call(g, 64, 3, DATA, 7, 0, 0, 0) == -22);
    ng_free(g);
}

static void wait_external(void) {
    NGGuest *g = session();
    assert(call(g, 198, 2, 2, 17, 0, 0, 0) == 3);
    assert(call(g, 198, 2, 2, 17, 0, 0, 0) == 4);
    ephemeral(g, 3);
    const uint32_t code[] = {0xd4000001, 0xd2800ba8, 0xd4000001};
    assert(ng_map_segment(g, 8192, (const uint8_t *)code, sizeof code, sizeof code,
                          NG_R | NG_X) == NG_RUNNING);
    g->step_limit = 10000;
    g->report.pc = 8192;
    g->x[8] = 63;
    g->x[0] = 3;
    g->x[1] = RESULT;
    g->x[2] = 5;
    assert(ng_run(g, 16) == NG_RUNNING && g->report.pc == 8192);
    assert(ng_write(g, DATA, "ready", 5));
    assert(call(g, 206, 4, DATA, 5, 0, ADDR, 16) == 5);
    g->x[8] = 63;
    g->x[0] = 3;
    g->x[1] = RESULT;
    g->x[2] = 5;
    for (int i = 0; i < 1000 && ng_run(g, 16) == NG_RUNNING; ++i) {}
    assert(g->report.status == NG_EXITED && g->report.exit_code == 5);
    ng_free(g);
}

static void wait_poll(bool epoll) {
    NGGuest *g = session();
    assert(call(g, 198, 2, 2, 17, 0, 0, 0) == 3);
    ephemeral(g, 3);
    const uint32_t code[] = {0xd4000001, 0xd2800ba8, 0xd4000001};
    assert(ng_map_segment(g, 8192, (const uint8_t *)code, sizeof code, sizeof code,
                          NG_R | NG_X) == NG_RUNNING);
    g->step_limit = 10000;
    g->report.pc = 8192;
    if (epoll) {
        const uint64_t event[] = {1, 42};
        assert(ng_write(g, DATA, event, sizeof event));
        assert(call(g, 20, 0, 0, 0, 0, 0, 0) == 4);
        assert(call(g, 21, 4, 1, 3, DATA, 0, 0) == 0);
        g->x[8] = 22;
        g->x[0] = 4;
        g->x[1] = RESULT;
        g->x[2] = 1;
        g->x[3] = 3;
    } else {
        const uint32_t watch[] = {3, 1};
        const uint64_t delay[] = {0, 3000000};
        assert(ng_write(g, DATA, watch, sizeof watch));
        assert(ng_write(g, RESULT, delay, sizeof delay));
        g->x[8] = 73;
        g->x[0] = DATA;
        g->x[1] = 1;
        g->x[2] = RESULT;
        g->x[3] = 0;
    }
    for (int i = 0; i < 50 && ng_run(g, 32) == NG_RUNNING; ++i) {}
    assert(g->report.status == NG_EXITED && !g->report.exit_code);
    assert(g->idle_us >= 2990 && g->idle_us <= 3000);
    ng_free(g);
}

int main(void) {
    tcp();
    udp();
    dns();
    wait_external();
    wait_poll(false);
    wait_poll(true);
    puts("PASS: offline default, IPv4 loopback TCP/UDP, DNS A/AAAA/NXDOMAIN, FD lifetime, read and poll waits");
    return 0;
}
