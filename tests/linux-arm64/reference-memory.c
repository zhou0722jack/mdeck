// SPDX-License-Identifier: GPL-3.0-or-later
#include "p3-syscall.h"

static int probe(void) {
    enum { MAP_PRIVATE = 2, N = 8192 };
    long mem = call(MMAP, 0, N, PROT_RW, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (mem < 0) return 1;
    volatile unsigned char *bytes = (volatile unsigned char *)mem;
    for (unsigned i = 0; i < N; i += 11) bytes[i] = (unsigned char)(i * 37 + 9);
    unsigned digest = 2166136261u;
    for (unsigned i = 0; i < N; ++i) digest = (digest ^ bytes[i]) * 16777619u;
    if (call(MUNMAP, mem, N, 0, 0, 0, 0)) return 2;
    return call(WRITE, 1, (long)&digest, sizeof digest, 0, 0, 0) == sizeof digest ? 0 : 3;
}
