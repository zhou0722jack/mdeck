// SPDX-License-Identifier: GPL-3.0-or-later
// Linux AArch64 uses LP64. Declare the small libc surface without target headers.
#ifdef NG_GLIBC
typedef unsigned long pthread_t;
#else
typedef struct __pthread *pthread_t;
// musl's interpreter initializes TLS before transferring control to _start.
__asm__(".global _start\n"
        "_start:\n"
        "bl main\n"
        "bl exit\n");
#endif

extern int pthread_create(pthread_t *, const void *, void *(*)(void *), void *);
extern int pthread_join(pthread_t, void **);
extern int getpid(void);
extern int gettid(void);
extern int printf(const char *, ...);

static _Thread_local volatile int local = 37;

struct result {
    int pid, tid, shared;
};

static void *worker(void *arg) {
    struct result *r = arg;
    r->pid = getpid();
    r->tid = gettid();
    local += r->shared;
    r->shared = local;
    return arg;
}

int main(void) {
    pthread_t thread;
    int parent_pid = getpid(), parent_tid = gettid();
    struct result r = {0, 0, 5};
    void *joined = 0;
    if (local != 37) return 10;
    local = 7;
    int error = pthread_create(&thread, 0, worker, &r);
    if (error) {
        printf("pthread_create failed: %d\n", error);
        return 11;
    }
    error = pthread_join(thread, &joined);
    if (error) {
        printf("pthread_join failed: %d\n", error);
        return 12;
    }
    if (joined != &r) return 13;
    if (parent_pid <= 0 || r.pid != parent_pid) return 14;
    if (parent_tid <= 0 || r.tid <= 0 || r.tid == parent_tid) return 15;
    if (gettid() != parent_tid || local != 7 || r.shared != 42) return 16;
    // Reuse the scheduler after the first join and keep two workers alive at once.
    pthread_t workers[2];
    struct result more[2] = {{0, 0, 1}, {0, 0, 2}};
    for (int i = 0; i < 2; ++i)
        if (pthread_create(&workers[i], 0, worker, &more[i])) return 17;
    for (int i = 1; i >= 0; --i) {
        if (pthread_join(workers[i], &joined) || joined != &more[i]) return 18;
        if (more[i].pid != parent_pid || more[i].tid == parent_tid ||
            more[i].shared != 38 + i) return 19;
    }
    if (more[0].tid == more[1].tid || local != 7) return 20;
    printf("pthread: distinct tids, shared=%d, tls=%d/%d\n", r.shared, local, r.shared);
    return 0;
}
