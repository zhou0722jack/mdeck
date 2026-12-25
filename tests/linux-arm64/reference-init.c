// SPDX-License-Identifier: GPL-3.0-or-later
// PID 1 in a throwaway ARM64 Linux initramfs. Each sample has a fresh
// address space and a pipe so the serial terminal cannot rewrite its bytes.
#include "p3-syscall.h"
#include "reference-cases.h"

static void print(const char *s) {
    long size = 0;
    while (s[size]) ++size;
    call(WRITE, 1, (long)s, size, 0, 0, 0);
}

static void hex(unsigned char *dst, unsigned byte) {
    static const char digits[] = "0123456789abcdef";
    dst[0] = digits[(byte >> 4) & 15];
    dst[1] = digits[byte & 15];
}

static int probe(void) {
    enum { DUP3 = 24, CLOSE = 57, PIPE2 = 59, READ = 63, REBOOT = 142, UNAME = 160, EXECVE = 221 };
    char uts[6][65];
    if (call(UNAME, (long)uts, 0, 0, 0, 0, 0)) return 10;
    print("NGKERNEL ");
    print(uts[0]);
    print(" ");
    print(uts[2]);
    print(" ");
    print(uts[4]);
    print("\n");
    for (unsigned i = 0; i < sizeof cases / sizeof *cases; ++i) {
        int fds[2], status;
        if (call(PIPE2, (long)fds, 0, 0, 0, 0, 0)) return 1;
        long pid = call(CLONE, SIGCHLD, 0, 0, 0, 0, 0);
        if (pid < 0) return 2;
        if (!pid) {
            const char *args[] = {cases[i], 0};
            if (call(DUP3, fds[1], 1, 0, 0, 0, 0) != 1) return 3;
            call(CLOSE, fds[0], 0, 0, 0, 0, 0);
            call(CLOSE, fds[1], 0, 0, 0, 0, 0);
            call(EXECVE, (long)args[0], (long)args, (long)&args[1], 0, 0, 0);
            return 127;
        }
        call(CLOSE, fds[1], 0, 0, 0, 0, 0);
        unsigned char text[1024], data[256];
        long used = 5;
        for (;;) {
            long n = call(READ, fds[0], (long)data, sizeof data, 0, 0, 0);
            if (n < 0 || used + 2*n >= (long)sizeof text) return 4;
            if (!n) break;
            for (long j = 0; j < n; ++j, used += 2) hex(text + used, data[j]);
        }
        call(CLOSE, fds[0], 0, 0, 0, 0, 0);
        if (call(WAIT4, pid, (long)&status, 0, 0, 0, 0) != pid) return 5;
        hex(text, status >> 8);
        hex(text + 2, status);
        text[4] = ' ';
        text[used++] = '\n';
        print("NGREF ");
        print(cases[i]);
        print(" ");
        call(WRITE, 1, (long)text, used, 0, 0, 0);
    }
    print("NGREF done\n");
    call(REBOOT, 0xfee1dead, 672274793, 0x4321fedc, 0, 0, 0);
    return 6;
}
