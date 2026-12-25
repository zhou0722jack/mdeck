// SPDX-License-Identifier: GPL-3.0-or-later
#include "p3-syscall.h"

enum { FUTEX = 98, WAIT = 0, WAKE = 1, EAGAIN = 11 };

static long publish(int *word, int value) {
    __atomic_store_n(word, value, __ATOMIC_RELEASE);
    return call(FUTEX, (long)word, WAKE, 1, 0, 0, 0);
}

// Return the expected wake count, including when the peer published first.
static int receive(int *word, int expected) {
    long rc = call(FUTEX, (long)word, WAIT, 0, 0, 0, 0);
    if (rc != 0 && rc != -EAGAIN) return -1;
    if (__atomic_load_n(word, __ATOMIC_ACQUIRE) != expected) return -1;
    return rc == 0;
}

static int probe(void) {
    long page = call(MMAP, 0, 4096, PROT_RW, MAP_SHARED | MAP_ANON, -1, 0);
    if (page < 0) return 1;
    int *words = (int *)page;
    long pid = call(CLONE, SIGCHLD, 0, 0, 0, 0, 0);
    if (pid < 0) return 2;
    if (!pid) {
        long ready_count = publish(&words[0], 17);
        int data_count = receive(&words[1], 42);
        if (ready_count < 0 || ready_count > 1 || data_count < 0) return 10;
        return 40 + (int)ready_count * 2 + data_count;
    }

    int ready_count = receive(&words[0], 17);
    long data_count = publish(&words[1], 42);
    int status = 0;
    if (call(WAIT4, pid, (long)&status, 0, 0, 0, 0) != pid) return 3;
    if (ready_count < 0 || data_count < 0 || data_count > 1) return 4;
    if (status != ((40 + ready_count * 2 + data_count) << 8)) return 5;
    if (call(MUNMAP, page, 4096, 0, 0, 0, 0)) return 6;
    static const char ok[] = "p3: shared futex wait wake ok\n";
    return call(WRITE, 1, (long)ok, sizeof ok - 1, 0, 0, 0) == sizeof ok - 1 ? 0 : 7;
}
