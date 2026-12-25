#!/usr/bin/env python3
"""Build 98 regression checks for Win64 Steam CEF rapid-respawn grace waiting:
1. Static wiring checks on virtual_ios.c, process_ios.c, steam_cef_pools.h, and build.sh.
2. ASan+UBSan execution of extracted grant ledger, ios_steam_cef_reap_dead, and
   ios_steam_cef_reap_dead_wait covering:
   - 0 dead grants (0 sleeps, 0 frees)
   - already-expired dead grants (0 sleeps, immediate reap + 8 GiB cage re-hold)
   - rapid respawn (<2000 ms after death): waits remaining grace outside virtual_mutex,
     never sleeps holding virtual_mutex, reaps all 6 pools, restores 8 GiB cage hold
   - staggered dead helpers: reaps earlier helper at its expiry then waits for the next
   - persistent free failure: terminates cleanly with no infinite spin loop
"""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
NATIVE = ROOT / 'build/ntdll-unix'
virtual_src = (NATIVE / 'virtual_ios.c').read_text()
process_src = (NATIVE / 'process_ios.c').read_text()
pools_h = (NATIVE / 'steam_cef_pools.h').read_text()
build_sh = (NATIVE / 'build.sh').read_text()

assert 'void ios_steam_cef_reap_dead_wait(uint64_t max_wait_ms);' in pools_h
assert 'ios_steam_cef_reap_dead_wait' in build_sh
assert 'ios_steam_cef_reap_dead();' in process_src
assert 'ios_steam_cef_reap_dead_wait(2050ULL);' in process_src
assert 'ios_steam_cef_reap_dead_wait(IOS_STEAM_CEF_REAP_GRACE_MS + 50ULL);' in virtual_src
assert '[steam-cef-reap-wait]' in virtual_src

start_marker = '#define IOS_STEAM_CEF_GRANT_MAX 32'
start_idx = virtual_src.index(start_marker)
settled_idx = virtual_src.index('static void ios_wow_reclaim_settled_spilled_windows(void)', start_idx)
reap_start = virtual_src.index('void ios_steam_cef_reap_dead(void)', settled_idx)
wait_end = virtual_src.index('\n#endif', reap_start)
reap_and_wait_block = (
    virtual_src[start_idx:settled_idx]
    + 'static void ios_wow_reclaim_settled_spilled_windows(void) {}\n'
    + virtual_src[reap_start:wait_end]
)

harness = r'''
#include <assert.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>

typedef uint32_t NTSTATUS;
typedef size_t SIZE_T;
typedef uintptr_t ULONG_PTR;
typedef uint64_t mach_vm_address_t;
typedef uint64_t mach_vm_size_t;
typedef int kern_return_t;
typedef struct { void *AllocationBase; unsigned State; } MEMORY_BASIC_INFORMATION;
#define MemoryBasicInformation 0
#define MEM_FREE 0x10000u
#define MEM_RELEASE 0x8000u
#define STATUS_SUCCESS 0u
#define STATUS_MEMORY_NOT_ALLOCATED 0xc00000a0u
#define KERN_SUCCESS 0
#define VM_FLAGS_FIXED 0
#define MEMORY_OBJECT_NULL 0
#define VM_PROT_NONE 0
#define VM_PROT_ALL 7
#define VM_INHERIT_COPY 1
#define IOS_CAGE_BASE 0x7200000000ULL
#define NtCurrentProcess() ((void *)(intptr_t)-1)
#define mach_task_self() 0

typedef struct { void *Peb; } FakeTeb;
static FakeTeb fake_teb;
static FakeTeb *NtCurrentTeb(void) { return &fake_teb; }
static pthread_mutex_t virtual_mutex;
static unsigned virtual_depth;
static int ios_steam_cef_cage_held = 0;
static int ios_steam_cef_session_active = 0;
static int ios_cage_holdback_live = 0;
static int ios_cage_window_tail_live = 0;

static void server_enter_uninterrupted_section(pthread_mutex_t *m, sigset_t *s) {
    (void)s;
    assert(!pthread_mutex_lock(m));
    virtual_depth++;
}
static void server_leave_uninterrupted_section(pthread_mutex_t *m, sigset_t *s) {
    (void)s;
    assert(virtual_depth);
    virtual_depth--;
    assert(!pthread_mutex_unlock(m));
}
static void *find_view_range(void *b, size_t s) { (void)b; (void)s; return NULL; }

static uint64_t now_ms = 10000;
static unsigned sleep_calls = 0;
static uint64_t total_slept_ms = 0;

static int test_clock_gettime(clockid_t clock, struct timespec *ts) {
    assert(clock == CLOCK_MONOTONIC);
    ts->tv_sec = (time_t)(now_ms / 1000ULL);
    ts->tv_nsec = (long)((now_ms % 1000ULL) * 1000000ULL);
    return 0;
}
#define clock_gettime test_clock_gettime

static int test_nanosleep(const struct timespec *req, struct timespec *rem) {
    (void)rem;
    /* Sleeping while holding virtual_mutex would stall every Wine thread. */
    assert(!virtual_depth);
    assert(req && req->tv_sec >= 0 && req->tv_nsec >= 0 && req->tv_nsec < 1000000000L);
    uint64_t ms = (uint64_t)req->tv_sec * 1000ULL + (uint64_t)req->tv_nsec / 1000000ULL;
    sleep_calls++;
    total_slept_ms += ms;
    now_ms += ms;
    return 0;
}
#define nanosleep test_nanosleep

static uint64_t live_bases[16];
static int live_n;
static int free_calls, free_attempts, rehold_calls;
static NTSTATUS injected_free_status;

static NTSTATUS NtQueryVirtualMemory(void *p, void *addr, int cls, MEMORY_BASIC_INFORMATION *mbi, size_t sz, size_t *ret) {
    (void)p; (void)cls; (void)sz; (void)ret;
    assert(virtual_depth);
    for (int i = 0; i < live_n; i++) {
        if (live_bases[i] == (uint64_t)(ULONG_PTR)addr) {
            mbi->AllocationBase = addr;
            mbi->State = 0x2000;
            return STATUS_SUCCESS;
        }
    }
    mbi->AllocationBase = NULL;
    mbi->State = MEM_FREE;
    return STATUS_SUCCESS;
}

static NTSTATUS NtFreeVirtualMemory(void *p, void **addr, SIZE_T *sz, unsigned type) {
    (void)p; (void)sz;
    assert(type == MEM_RELEASE);
    assert(virtual_depth);
    free_attempts++;
    if (injected_free_status) return injected_free_status;
    uint64_t b = (uint64_t)(ULONG_PTR)*addr;
    for (int i = 0; i < live_n; i++) {
        if (live_bases[i] == b) {
            live_bases[i] = live_bases[--live_n];
            free_calls++;
            return STATUS_SUCCESS;
        }
    }
    return STATUS_MEMORY_NOT_ALLOCATED;
}

static kern_return_t mach_vm_map(int task, mach_vm_address_t *addr, mach_vm_size_t size,
                                 uint64_t mask, int flags, int obj, uint64_t off, int copy,
                                 int cur, int max, int inh) {
    (void)task; (void)mask; (void)flags; (void)obj; (void)off; (void)copy; (void)cur; (void)max; (void)inh;
    assert(*addr == IOS_CAGE_BASE && size == 0x200000000ULL);
    assert(virtual_depth);
    rehold_calls++;
    return KERN_SUCCESS;
}

''' + reap_and_wait_block + r'''

static void reset_counters(void) {
    sleep_calls = 0;
    total_slept_ms = 0;
    free_calls = 0;
    free_attempts = 0;
    rehold_calls = 0;
    injected_free_status = 0;
}

static void seed_helper_pools(void *peb) {
    static const uint64_t pool_bases[6] = {
        0x7b00000000ULL, 0x74ffff0000ULL, 0x7a00000000ULL,
        0x76ffff0000ULL, IOS_CAGE_BASE, 0x7900000000ULL
    };
    static const uint64_t pool_sizes[6] = {
        0x100000000ULL, 0x100010000ULL, 0x100000000ULL,
        0x100010000ULL, 0x200000000ULL, 0x100000000ULL
    };
    for (int i = 0; i < 6; i++) {
        live_bases[live_n++] = pool_bases[i];
        ios_steam_cef_grant_add(peb, pool_bases[i], pool_sizes[i], pool_bases[i] == IOS_CAGE_BASE);
    }
}

int main(void) {
    pthread_mutexattr_t attr;
    assert(!pthread_mutexattr_init(&attr));
    assert(!pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE));
    assert(!pthread_mutex_init(&virtual_mutex, &attr));
    assert(!pthread_mutexattr_destroy(&attr));

    void *peb1 = (void *)0x1111, *peb2 = (void *)0x2222, *peb3 = (void *)0x3333;

    /* 1. Zero dead grants -> 0 sleeps, 0 frees */
    fake_teb.Peb = peb2;
    reset_counters();
    ios_steam_cef_reap_dead_wait(2050ULL);
    assert(sleep_calls == 0 && total_slept_ms == 0 && free_calls == 0);

    /* 2. Already-expired dead grants -> 0 sleeps, immediate reap + cage re-hold */
    seed_helper_pools(peb1);
    fake_teb.Peb = peb1;
    ios_steam_cef_grants_mark_dead(peb1);
    now_ms += IOS_STEAM_CEF_REAP_GRACE_MS;
    fake_teb.Peb = peb2;
    ios_steam_cef_cage_held = 0;
    reset_counters();
    ios_steam_cef_reap_dead_wait(2050ULL);
    assert(sleep_calls == 0 && total_slept_ms == 0);
    assert(free_calls == 6 && live_n == 0 && ios_steam_cef_grant_n == 0 && ios_steam_cef_grant_dead_n == 0);
    assert(rehold_calls == 1 && ios_steam_cef_cage_held == 1);

    /* 3. Rapid respawn (+800 ms after death) -> waits remaining 1200 ms, reaps all 6 pools */
    seed_helper_pools(peb1);
    fake_teb.Peb = peb1;
    ios_steam_cef_grants_mark_dead(peb1);
    now_ms += 800;
    fake_teb.Peb = peb2;
    ios_steam_cef_cage_held = 0;
    reset_counters();
    ios_steam_cef_reap_dead_wait(2050ULL);
    assert(sleep_calls == 1 && total_slept_ms == 1200);
    assert(free_calls == 6 && live_n == 0 && ios_steam_cef_grant_n == 0 && ios_steam_cef_grant_dead_n == 0);
    assert(rehold_calls == 1 && ios_steam_cef_cage_held == 1);

    /* 4. Staggered dead helpers (peb1 died at t, peb2 died at t+500; reap_wait at t+600) */
    live_bases[live_n++] = 0x7a00000000ULL;
    ios_steam_cef_grant_add(peb1, 0x7a00000000ULL, 0x100000000ULL, 0);
    ios_steam_cef_grants_mark_dead(peb1);
    now_ms += 500;
    live_bases[live_n++] = 0x7900000000ULL;
    ios_steam_cef_grant_add(peb2, 0x7900000000ULL, 0x100000000ULL, 0);
    ios_steam_cef_grants_mark_dead(peb2);
    now_ms += 100; /* now at t+600; peb1 ready at t+2000 (+1400ms), peb2 ready at t+2500 (+1900ms) */
    fake_teb.Peb = peb3;
    reset_counters();
    ios_steam_cef_reap_dead_wait(2050ULL);
    assert(sleep_calls == 2 && total_slept_ms == 1900);
    assert(free_calls == 2 && live_n == 0 && ios_steam_cef_grant_n == 0 && ios_steam_cef_grant_dead_n == 0);

    /* 5. Persistent free failure terminates cleanly without spinning */
    live_bases[live_n++] = 0x7800000000ULL;
    ios_steam_cef_grant_add(peb1, 0x7800000000ULL, 0x100000000ULL, 0);
    ios_steam_cef_grants_mark_dead(peb1);
    now_ms += IOS_STEAM_CEF_REAP_GRACE_MS;
    reset_counters();
    injected_free_status = 0xc0000018u;
    ios_steam_cef_reap_dead_wait(2050ULL);
    assert(free_attempts <= 3 && free_calls == 0 && ios_steam_cef_grant_n == 1 && ios_steam_cef_grant_dead_n == 1);

    /* Cleanup grant ledger */
    injected_free_status = 0;
    ios_steam_cef_reap_dead_wait(0);
    assert(live_n == 0 && ios_steam_cef_grant_n == 0 && ios_steam_cef_grant_dead_n == 0);
    assert(!virtual_depth);
    assert(!pthread_mutex_destroy(&virtual_mutex));
    puts("PASS: Build 98 ios_steam_cef_reap_dead_wait handles rapid respawn, staggered exits, and persistent failures without holding virtual_mutex during sleep");
    return 0;
}
'''

with tempfile.TemporaryDirectory(prefix='mdeck-b98-cef-') as tmp:
    src = Path(tmp) / 'test_b98_reap.c'
    exe = Path(tmp) / 'test_b98_reap'
    src.write_text(harness)
    subprocess.run([
        'xcrun', 'clang', '-std=gnu11', '-Wall', '-Wextra', '-Werror', '-pthread',
        '-DWINE_IOS=1', '-fsanitize=address,undefined', '-fno-sanitize-recover=all',
        str(src), '-o', str(exe)
    ], check=True)
    subprocess.run([str(exe)], check=True)
