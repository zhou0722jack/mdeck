// SPDX-License-Identifier: GPL-3.0-or-later
#include "p3-syscall.h"

enum { CLOSE = 57, PIPE2 = 59, READ = 63, SOCKETPAIR = 199, AF_UNIX = 1, SOCK_STREAM = 1 };

static long close_fd(int fd) {
    return call(CLOSE, fd, 0, 0, 0, 0, 0);
}

static long transfer(int operation, int fd, unsigned char *byte) {
    return call(operation, fd, (long)byte, 1, 0, 0, 0);
}

static int probe(void) {
    int pipe[2], sock[2], status = 0;
    unsigned char byte = 0;
    volatile int private_value = 17;
    long page = call(MMAP, 0, 4096, PROT_RW, MAP_SHARED | MAP_ANON, -1, 0);
    if (page < 0) return 1;
    volatile int *shared = (volatile int *)page;
    *shared = 5;
    if (call(PIPE2, (long)pipe, 0, 0, 0, 0, 0)) return 2;
    if (call(SOCKETPAIR, AF_UNIX, SOCK_STREAM, 0, (long)sock, 0, 0)) return 3;

    long pid = call(CLONE, SIGCHLD, 0, 0, 0, 0, 0);
    if (pid < 0) return 4;
    if (!pid) {
        if (close_fd(pipe[1]) || close_fd(sock[0])) return 10;
        if (transfer(READ, pipe[0], &byte) != 1 || byte != 37) return 11;
        if (transfer(READ, pipe[0], &byte) != 0) return 12;
        private_value = 99;
        *shared += 37;
        byte = (unsigned char)*shared;
        if (transfer(WRITE, sock[1], &byte) != 1) return 13;
        // Intentionally leave sock[1] open. Process exit must release this end.
        return 42;
    }

    if (close_fd(pipe[0]) || close_fd(sock[1])) return 20;
    byte = 37;
    if (transfer(WRITE, pipe[1], &byte) != 1 || close_fd(pipe[1])) return 21;
    long received = transfer(READ, sock[0], &byte);
    if (call(WAIT4, pid, (long)&status, 0, 0, 0, 0) != pid) return 22;
    if (status != (42 << 8)) return (status & 255) ? 23 : 100 + (status >> 8);
    if (received != 1 || byte != 42) return 24;
    if (transfer(READ, sock[0], &byte) != 0 || close_fd(sock[0])) return 25;
    if (private_value != 17 || *shared != 42) return 26;
    if (call(MUNMAP, page, 4096, 0, 0, 0, 0)) return 27;
    static const char ok[] = "p3: pipe socketpair shared wait ok\n";
    return call(WRITE, 1, (long)ok, sizeof ok - 1, 0, 0, 0) == sizeof ok - 1 ? 0 : 28;
}
