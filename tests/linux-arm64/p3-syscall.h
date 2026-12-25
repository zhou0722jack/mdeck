// SPDX-License-Identifier: GPL-3.0-or-later
// Freestanding Linux AArch64 probes. No host headers, libc or root image required.
#ifndef NG_TEST_P3_SYSCALL_H
#define NG_TEST_P3_SYSCALL_H

enum {
    WRITE = 64, EXIT = 93, MUNMAP = 215, CLONE = 220, MMAP = 222, WAIT4 = 260,
    SIGCHLD = 17, PROT_RW = 3, MAP_SHARED = 1, MAP_ANON = 32
};

static long call(long nr, long a, long b, long c, long d, long e, long f) {
    register long x0 __asm__("x0") = a;
    register long x1 __asm__("x1") = b;
    register long x2 __asm__("x2") = c;
    register long x3 __asm__("x3") = d;
    register long x4 __asm__("x4") = e;
    register long x5 __asm__("x5") = f;
    register long x8 __asm__("x8") = nr;
    __asm__ volatile("svc #0" : "+r"(x0)
                     : "r"(x1), "r"(x2), "r"(x3), "r"(x4), "r"(x5), "r"(x8)
                     : "memory", "cc");
    return x0;
}

static int probe(void);

__attribute__((noreturn)) void _start(void) {
    call(EXIT, probe(), 0, 0, 0, 0, 0);
    __builtin_trap();
}

#endif
