// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define CHECK(expr) do { if (!(expr)) { \
    fprintf(stderr, "%s:%d: %s\n", __FILE__, __LINE__, #expr); \
    exit(EXIT_FAILURE); \
} } while (0)

static void check_mixed_permissions(NGGuest *g) {
    // Two 4 KiB mappings in one 16 KiB region, with an unmapped page between.
    const uint64_t text = 0x960000, data = 0x962540;
    const uint8_t code[] = {0x1f, 0x20, 0x03, 0xd5};
    const uint8_t value[] = {1, 2, 3, 4};
    uint8_t buf[4];
    CHECK(NG_PAGE_SIZE == 4096);
    CHECK(ng_map_segment(g, text, code, sizeof code, 0x9e8, NG_R | NG_X) == NG_RUNNING);
    CHECK(ng_map_segment(g, data, value, sizeof value, 64, NG_R | NG_W) == NG_RUNNING);
    CHECK(!ng_write(g, text, value, sizeof value));
    CHECK(ng_read(g, text, buf, sizeof buf, NG_X));
    CHECK(memcmp(buf, code, sizeof buf) == 0);
    CHECK(!ng_read(g, text + NG_PAGE_SIZE, buf, sizeof buf, NG_R));
    CHECK(!ng_read(g, data, buf, sizeof buf, NG_X));
    CHECK(ng_read(g, data, buf, sizeof buf, NG_R));
    CHECK(memcmp(buf, value, sizeof buf) == 0);
    CHECK(ng_write(g, data, code, sizeof code));
    CHECK(ng_read(g, data, buf, sizeof buf, NG_R));
    CHECK(memcmp(buf, code, sizeof buf) == 0);
}

static void check_cross_page(NGGuest *g) {
    const uint64_t boundary = 4 * NG_PAGE_SIZE;
    const uint8_t value[] = {1, 2, 3, 4};
    const uint8_t other[] = {5, 6, 7, 8};
    const uint8_t zero[4] = {0};
    uint8_t buf[4];
    CHECK(ng_map_segment(g, boundary - 2, value, 4, NG_PAGE_SIZE + 2, NG_R | NG_W) == NG_RUNNING);
    CHECK(ng_read(g, boundary - 2, buf, 4, NG_R));
    CHECK(memcmp(buf, value, 4) == 0);
    CHECK(ng_read(g, boundary + 2, buf, 4, NG_R));
    CHECK(memcmp(buf, zero, 4) == 0);
    CHECK(ng_write(g, boundary - 2, other, 4));
    CHECK(ng_read(g, boundary - 2, buf, 4, NG_R));
    CHECK(memcmp(buf, other, 4) == 0);

    // Failure on the second page must not touch the first page or the read buffer.
    const uint64_t end = boundary + NG_PAGE_SIZE;
    CHECK(!ng_read(g, end - 2, buf, 4, NG_R));
    CHECK(memcmp(buf, other, 4) == 0);
    CHECK(!ng_write(g, end - 2, value, 4));
    CHECK(ng_map_segment(g, end, other, 4, NG_PAGE_SIZE, NG_R) == NG_RUNNING);
    CHECK(!ng_write(g, end - 2, value, 4));
    CHECK(ng_read(g, end - 2, buf, 4, NG_R));
    CHECK(buf[0] == 0 && buf[1] == 0 && buf[2] == 5 && buf[3] == 6);

    const uint64_t executable = end + NG_PAGE_SIZE;
    CHECK(ng_map_segment(g, executable, value, 4, NG_PAGE_SIZE, NG_X) == NG_RUNNING);
    memcpy(buf, other, 4);
    CHECK(!ng_read(g, executable - 2, buf, 4, NG_R));
    CHECK(memcmp(buf, other, 4) == 0);
    CHECK(ng_read(g, executable, buf, 4, NG_X));
    CHECK(memcmp(buf, value, 4) == 0);
}

static void check_limits(NGGuest *g) {
    const uint64_t limit = (uint64_t)NG_PAGE_SIZE * NG_PAGE_COUNT;
    const uint8_t src[] = {9, 10};
    uint8_t buf[2];
    CHECK(ng_map_segment(g, limit - 1, src, 1, 1, NG_R) == NG_RUNNING);
    CHECK(ng_read(g, limit - 1, buf, 1, NG_R) && buf[0] == 9);
    CHECK(!ng_read(g, limit - 1, buf, 2, NG_R));
    CHECK(!ng_read(g, UINT64_MAX, buf, 2, NG_R));
    CHECK(!ng_write(g, UINT64_MAX, src, 2));
    CHECK(ng_map_segment(g, limit - 3, src, 1, 1, NG_R) == NG_BAD_SEGMENT);
    CHECK(ng_map_segment(g, limit, src, 1, 1, NG_R) == NG_BAD_SEGMENT);
    CHECK(ng_map_segment(g, UINT64_MAX, src, 2, 2, NG_R) == NG_BAD_SEGMENT);
    CHECK(ng_map_segment(g, 0x1000, src, 2, UINT64_MAX, NG_R) == NG_BAD_SEGMENT);
    CHECK(ng_map_segment(g, 0x1000, src, 2, 1, NG_R) == NG_BAD_SEGMENT);
    CHECK(ng_map_segment(g, 0x1000, src, 2, 2, 8) == NG_BAD_SEGMENT);
    CHECK(ng_map_segment(g, 0x1000, src, 2, 2, NG_R | NG_W | NG_X) == NG_BAD_SEGMENT);
    CHECK(!ng_read(g, 0x1000, buf, 2, NG_R));
}

int main(void) {
    NGGuest *guest = calloc(1, sizeof *guest);
    CHECK(guest);
    check_mixed_permissions(guest);
    check_cross_page(guest);
    check_limits(guest);
    ng_free_pages(guest);
    free(guest);
    puts("PASS: guest page permissions, BSS, cross-page access, atomic faults and bounds");
    return 0;
}
