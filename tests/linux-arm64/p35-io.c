// SPDX-License-Identifier: GPL-3.0-or-later
// Cross-check the AArch64 kernel ABI without relying on the host's libc.
#include "p3-syscall.h"

static int probe(void) {
    enum { EPOLL_CREATE1 = 20, EPOLL_CTL = 21, EPOLL_PWAIT = 22, UNLINKAT = 35,
           FTRUNCATE = 46, OPENAT = 56, CLOSE = 57, PREAD = 67, FUTEX = 98,
           SOCKET = 198, BIND = 200, LISTEN = 201, ACCEPT = 202, CONNECT = 203,
           SENDMSG = 211, RECVMSG = 212, MSYNC = 227 };
    static const char name[] = "/tmp/ng-io-XXXXXX";
    static const struct { unsigned short family; char path[20]; } addr =
        {1, "\0ng-p35-io-test"};
    long file = call(OPENAT, -100, (long)name, 0xc2, 0600, 0, 0);
    if (file < 0) return 1;
    if (call(UNLINKAT, -100, (long)name, 0, 0, 0, 0)) return 2;
    if (call(FTRUNCATE, file, 4096, 0, 0, 0, 0)) return 3;
    long listener = call(SOCKET, 1, 1, 0, 0, 0, 0);
    if (listener < 0 || call(BIND, listener, (long)&addr, sizeof addr, 0, 0, 0) ||
        call(LISTEN, listener, 1, 0, 0, 0, 0)) return 4;
    long client = call(SOCKET, 1, 1, 0, 0, 0, 0);
    if (client < 0 || call(CONNECT, client, (long)&addr, sizeof addr, 0, 0, 0)) return 5;
    long peer = call(ACCEPT, listener, 0, 0, 0, 0, 0);
    long ep = call(EPOLL_CREATE1, 0, 0, 0, 0, 0, 0);
    unsigned long event[2] = {1, 0x123456789abcdef0UL};
    if (peer < 0 || ep < 0 || call(EPOLL_CTL, ep, 1, peer, (long)event, 0, 0)) return 6;
    char token = 'X';
    long iov[2] = {(long)&token, 1};
    struct { long len; int level, type, fd, pad; } control = {20, 1, 1, (int)file, 0};
    long msg[7] = {0, 0, (long)iov, 1, (long)&control, sizeof control, 0};
    if (call(SENDMSG, client, (long)msg, 0, 0, 0, 0) != 1) return 7;
    if (call(CLOSE, file, 0, 0, 0, 0, 0)) return 8;
    event[0] = event[1] = 0;
    if (call(EPOLL_PWAIT, ep, (long)event, 1, 100, 0, 0) != 1 ||
        !(event[0] & 1) || event[1] != 0x123456789abcdef0UL) return 9;
    token = 0;
    control.fd = -1;
    if (call(RECVMSG, peer, (long)msg, 0, 0, 0, 0) != 1 ||
        token != 'X' || control.fd < 0 || control.len != 20) return 10;
    long page = call(MMAP, 0, 4096, PROT_RW, MAP_SHARED, control.fd, 0);
    if (page < 0) return 11;
    *(volatile int *)page = 42;
    if (call(MSYNC, page, 4096, 4, 0, 0, 0)) return 12;
    int value = 0;
    if (call(PREAD, control.fd, (long)&value, 4, 0, 0, 0) != 4 || value != 42) return 13;
    long timeout[2] = {0, 1000000};
    if (call(FUTEX, page, 0, 42, (long)timeout, 0, 0) != -110) return 14;
    static const char ok[] = "p35: fd transfer, mapped file and timeout ok\n";
    return call(WRITE, 1, (long)ok, sizeof ok - 1, 0, 0, 0) == sizeof ok - 1 ? 0 : 15;
}
