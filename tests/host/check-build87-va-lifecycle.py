#!/usr/bin/env python3
"""Build 87 regression checks:
1) Fix A: 4 GiB guarded pools pair into 0x74ffff0000 and 0x76ffff0000, keeping
   0x78 (V8 4 GiB cage), 0x72..0x73 (8 GiB cppgc cage), and 0x71 (WoW64) clean.
2) Fix C: Dead helper grants are NOT unmapped on mark_dead, and after the
   grace ios_steam_cef_reap_dead releases them and restores the 8 GiB cage hold.
3) Fix B & Fix D: targeted [stack-pocket] fallback and dynamic libcef [coderange].
"""
from pathlib import Path
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
NATIVE = ROOT / 'build/ntdll-unix'
virtual_src = (NATIVE / 'virtual_ios.c').read_text()
process_src = (NATIVE / 'process_ios.c').read_text()

# Static wiring checks for Fix B, C, D
assert '[stack-pocket]' in virtual_src
assert '0x7400000000ULL, 0x74ffff0000ULL' in virtual_src
assert '0x7600000000ULL, 0x76ffff0000ULL' in virtual_src
assert 'ios_libcef_base' in virtual_src
assert '!strcasecmp(ios_mod_name,"libcef.dll")' in virtual_src
assert 'ios_steam_cef_grants_mark_dead(teb->Peb);' in process_src
assert 'ios_steam_cef_reap_dead();' in process_src
assert '[steam-cef-reap]' in virtual_src
assert 'cr_high = libcef - 1;' in virtual_src
free_start = virtual_src.index('NTSTATUS WINAPI NtFreeVirtualMemory(')
free_end = virtual_src.index('\n}\n', free_start) + 3
free_function = virtual_src[free_start:free_end]
assert free_function.count('ios_steam_cef_grant_untrack(') == 1
assert 'const int ios_steam_cef_full_release = type == MEM_RELEASE && !size;' in free_function
success_start = free_function.index('    if (status == STATUS_SUCCESS)\n')
success_end = free_function.index('\n    }', success_start) + len('\n    }')
release_success = free_function[success_start:success_end]
assert 'ios_steam_cef_grant_untrack(' in release_success
assert free_function.index('status = free_pages(') < success_start

# Extract the Build 87 grant-ledger + reap_dead block from virtual_ios.c
start_marker = '#define IOS_STEAM_CEF_GRANT_MAX 32'
end_marker = '        dprintf(2, "[steam-cef-reap]'
start_idx = virtual_src.index(start_marker)
settled_idx = virtual_src.index('static void ios_wow_reclaim_settled_spilled_windows(void)', start_idx)
end_idx = virtual_src.index('\n#endif', virtual_src.index(end_marker))
reap_function_start = virtual_src.index('void ios_steam_cef_reap_dead(void)', settled_idx)
reap_function_end = virtual_src.index('\n}', virtual_src.index('for (;;)', reap_function_start)) + 2
reap_block = (virtual_src[start_idx:settled_idx] +
              'static void ios_wow_reclaim_settled_spilled_windows(void) {}\n' +
              virtual_src[reap_function_start:reap_function_end])

# Build fake 4 GiB patched chrome_elf image matching SteamCEFSmallPoolsCheck
small_mapped = bytearray(0x166000)
small_mapped[:2] = b'MZ'
struct.pack_into('<I', small_mapped, 0x3c, 0x80)
small_mapped[0x80:0x84] = b'PE\0\0'
struct.pack_into('<H', small_mapped, 0x84, 0x8664)
struct.pack_into('<I', small_mapped, 0x88, 0x66956fee)
struct.pack_into('<I', small_mapped, 0xd0, len(small_mapped))
small_mapped[0x47bf0:0x47bf0+32] = bytes.fromhex(
    '4157415641554154565755534883ec384c89ce4c89c74889d34989cf448bb424')
small_mapped[0xe3780:0xe3780+17] = bytes.fromhex(
    '4889d048b900000000ffffffff4821d148')

with tempfile.TemporaryDirectory(prefix='mdeck-b87-') as tmp:
    folder = Path(tmp)
    img_path = folder / 'small.bin'
    img_path.write_bytes(small_mapped)

    # Test 1: Fix A 15-slot layout test (FEX 0x7c..0x7f, libcef in 0x7b)
    fix_a_c = folder / 'test_fix_a.c'
    fix_a_c.write_text(r'''
#include <assert.h>
#include <errno.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "steam_cef_pools.h"

void madeira_steam_cef_address_failure(const char *v) { (void)v; abort(); }
void madeira_steam_initial_window_failure(const char *v) { (void)v; abort(); }

static const char run[] = "00000000-0000-4000-8000-000000000087";
static uint16_t helper[160];
static size_t chars;
static uint64_t bases[16], sizes[16];
static unsigned count;

static int overlaps(uint64_t b, uint64_t s) {
    for (unsigned i = 0; i < count; i++)
        if (b < bases[i] + sizes[i] && bases[i] < b + s) return 1;
    return 0;
}

static unsigned fixed(void *ctx, uint64_t base, uint64_t size) {
    (void)ctx;
    if (overlaps(base, size)) return 0xc0000018u;
    assert(count < 16);
    bases[count] = base;
    sizes[count++] = size;
    return 0;
}

int main(int argc, char **argv) {
    assert(argc == 2);
    unsigned char *image = calloc(1, 0x166000);
    FILE *f = fopen(argv[1], "rb");
    assert(image && f && fread(image, 1, 0x166000, f) == 0x166000);
    fclose(f);
    const char *path = "C:\\Program Files\\Steam Client\\bin\\cef\\cef.win64\\steamwebhelper.exe";
    chars = strlen(path);
    for (size_t i = 0; i < chars; i++) helper[i] = (unsigned char)path[i];
    ios_steam_cef_pool_image(run, 1, helper, chars, 0x8664, image, 0x166000);

    /* Occupy FEX 0x7c..0x80 and libcef.dll in 0x7b */
    bases[count] = 0x7c00000000ull; sizes[count++] = 0x400000000ull;
    bases[count] = 0x7befbe0000ull; sizes[count++] = 0x10000000ull;

    const uint64_t G4 = 0x100000000ull, GUARD = 0x10000ull;
    uint64_t p1 = 0, p2 = 0, p3 = 0, p4 = 0;
    assert(ios_steam_cef_pool_reserve(run, 1, helper, chars, 0x8664, 0x135400000000ull, G4, 0x2000, 1, 0x8000000000ull, fixed, NULL, &p1));
    assert(ios_steam_cef_pool_reserve(run, 1, helper, chars, 0x8664, 0x1353ffff0000ull, G4 + GUARD, 0x2000, 1, 0x8000000000ull, fixed, NULL, &p2));
    assert(ios_steam_cef_pool_reserve(run, 1, helper, chars, 0x8664, 0x135400000000ull, G4, 0x2000, 1, 0x8000000000ull, fixed, NULL, &p3));
    assert(ios_steam_cef_pool_reserve(run, 1, helper, chars, 0x8664, 0x1353ffff0000ull, G4 + GUARD, 0x2000, 1, 0x8000000000ull, fixed, NULL, &p4));

    assert(p1 == 0x7a00000000ull);
    assert(p2 == 0x74ffff0000ull);
    assert(p3 == 0x7900000000ull);
    assert(p4 == 0x76ffff0000ull);

    /* Slot 0x78 (V8 4 GiB), 0x72..0x73 (8 GiB cage), 0x71 (WoW64), and 0x74/0x76 pockets stay clean */
    assert(!overlaps(0x7800000000ull, G4));
    assert(!overlaps(0x7200000000ull, 2 * G4));
    assert(!overlaps(0x7100000000ull, G4));
    assert(!overlaps(0x7400000000ull, G4 - GUARD));
    assert(!overlaps(0x7600000000ull, G4 - GUARD));

    free(image);
    puts("PASS: Build 87 Fix A places 4 GiB regular at 0x7a/0x79 and guarded at 0x74ffff0000/0x76ffff0000, leaving 0x78, 0x72..0x73, 0x71, and 0x74/0x76 pockets clean");
    return 0;
}
''')
    fix_a_bin = folder / 'test_fix_a'
    subprocess.run([
        'xcrun', 'clang', '-std=gnu11', '-Wall', '-Wextra', '-Werror', '-pthread',
        '-fsanitize=address,undefined', '-I' + str(NATIVE),
        str(NATIVE / 'steam_cef_guard.c'), str(NATIVE / 'steam_cef_pools.c'),
        str(fix_a_c), '-o', str(fix_a_bin)
    ], check=True)
    subprocess.run([str(fix_a_bin), str(img_path)], check=True)

    # Test 2: Fix C delayed quiescent reap + 8 GiB cage re-hold
    fix_c_c = folder / 'test_fix_c.c'
    fix_c_c.write_text(r'''
#include <assert.h>
#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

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
#define MEM_DECOMMIT 0x4000u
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
static unsigned virtual_depth, unlock_generation;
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
    if (!--virtual_depth) unlock_generation++;
    assert(!pthread_mutex_unlock(m));
}
static void *find_view_range(void *b, size_t s) { (void)b; (void)s; return NULL; }
static uint64_t now_ms = 10000;
static int test_clock_gettime(clockid_t clock, struct timespec *ts) {
    assert(clock == CLOCK_MONOTONIC);
    ts->tv_sec = now_ms / 1000;
    ts->tv_nsec = (now_ms % 1000) * 1000000;
    return 0;
}
#define clock_gettime test_clock_gettime

static uint64_t live_bases[8];
static int live_n;
static int free_calls, rehold_calls;
static unsigned cage_release_generation;
static NTSTATUS injected_free_status;
static kern_return_t injected_rehold_status;

static void *check_allocator_excluded(void *unused) {
    (void)unused;
    assert(pthread_mutex_trylock(&virtual_mutex) == EBUSY);
    return NULL;
}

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
    if (injected_free_status) return injected_free_status;
    uint64_t b = (uint64_t)(ULONG_PTR)*addr;
    for (int i = 0; i < live_n; i++) {
        if (live_bases[i] == b) {
            if (b == IOS_CAGE_BASE) {
                pthread_t contender;
                assert(!pthread_create(&contender, NULL, check_allocator_excluded, NULL));
                assert(!pthread_join(contender, NULL));
                cage_release_generation = unlock_generation;
            }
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
    assert(virtual_depth && cage_release_generation == unlock_generation);
    rehold_calls++;
    return injected_rehold_status;
}

''' + reap_block + r'''

_Static_assert(IOS_STEAM_CEF_REAP_GRACE_MS == 2000ULL, "Production reap grace must be 2 seconds");
static int ios_thin_live_n;
static void ios_thin_released(void *base) { (void)base; assert(0); }
static void record_release_result(uint64_t address, SIZE_T original_size, unsigned type, NTSTATUS status) {
    void *base = (void *)(ULONG_PTR)address, *address_result;
    SIZE_T size = original_size ? original_size : 0x100000000ULL;
    void **addr_ptr = &address_result;
    SIZE_T *size_ptr = &size;
    const int ios_steam_cef_full_release = type == MEM_RELEASE && !original_size;
''' + release_success + r'''
}

int main(void) {
    pthread_mutexattr_t attr;
    assert(!pthread_mutexattr_init(&attr));
    assert(!pthread_mutexattr_settype(&attr, PTHREAD_MUTEX_RECURSIVE));
    assert(!pthread_mutex_init(&virtual_mutex, &attr));
    assert(!pthread_mutexattr_destroy(&attr));
    void *peb1 = (void *)0x1111, *peb2 = (void *)0x2222;
    fake_teb.Peb = peb1;
    live_bases[live_n++] = IOS_CAGE_BASE;
    live_bases[live_n++] = 0x7a00000000ULL;
    live_bases[live_n++] = 0x74ffff0000ULL;
    ios_steam_cef_grant_add(peb1, IOS_CAGE_BASE, 0x200000000ULL, 1);
    ios_steam_cef_grant_add(peb1, 0x7a00000000ULL, 0x100000000ULL, 0);
    ios_steam_cef_grant_add(peb1, 0x74ffff0000ULL, 0x100010000ULL, 0);
    ios_steam_cef_grant_add(peb1, 0x7900000000ULL, 0x100000000ULL, 0);
    /* The production success block preserves failed, partial, and decommit entries. */
    record_release_result(0x7900000000ULL, 0, MEM_RELEASE, 0xc0000018u);
    record_release_result(0x7900000000ULL, 0x1000, MEM_RELEASE, STATUS_SUCCESS);
    record_release_result(0x7900000000ULL, 0, MEM_DECOMMIT, STATUS_SUCCESS);
    assert(ios_steam_cef_grant_n == 4);
    record_release_result(0x7900000000ULL, 0, MEM_RELEASE, STATUS_SUCCESS);
    assert(ios_steam_cef_grant_n == 3);

    /* mark_dead must NOT unmap immediately */
    ios_steam_cef_grants_mark_dead(peb1);
    assert(free_calls == 0 && rehold_calls == 0 && live_n == 3 && ios_steam_cef_grant_dead_n == 3);

    /* Every point before the full two-second grace keeps the mappings live. */
    fake_teb.Peb = peb2;
    ios_steam_cef_reap_dead();
    assert(free_calls == 0 && live_n == 3);

    now_ms += IOS_STEAM_CEF_REAP_GRACE_MS - 1;
    ios_steam_cef_reap_dead();
    assert(free_calls == 0 && live_n == 3);

    /* At two seconds, helper #2 reaps helper #1 and restores the cage under one lock. */
    now_ms++;
    ios_steam_cef_reap_dead();
    assert(free_calls == 3 && live_n == 0 && ios_steam_cef_grant_n == 0 && ios_steam_cef_grant_dead_n == 0);
    assert(rehold_calls == 1 && ios_steam_cef_cage_held == 1);

    live_bases[live_n++] = 0x7900000000ULL;
    ios_steam_cef_grant_add(peb1, 0x7900000000ULL, 0x100000000ULL, 0);
    ios_steam_cef_grants_mark_dead(peb1);
    now_ms += IOS_STEAM_CEF_REAP_GRACE_MS;
    injected_free_status = 0xc0000018u;
    ios_steam_cef_reap_dead();
    assert(live_n == 1 && ios_steam_cef_grant_n == 1 && ios_steam_cef_grant_dead_n == 1);
    injected_free_status = 0;
    ios_steam_cef_reap_dead();
    assert(live_n == 0 && ios_steam_cef_grant_n == 0 && ios_steam_cef_grant_dead_n == 0);

    /* A failed no-overwrite re-hold never reports ownership of the cage. */
    ios_steam_cef_cage_held = 0;
    live_bases[live_n++] = IOS_CAGE_BASE;
    ios_steam_cef_grant_add(peb1, IOS_CAGE_BASE, 0x200000000ULL, 1);
    ios_steam_cef_grants_mark_dead(peb1);
    now_ms += IOS_STEAM_CEF_REAP_GRACE_MS;
    injected_rehold_status = 3;
    ios_steam_cef_reap_dead();
    assert(live_n == 0 && !ios_steam_cef_cage_held && !ios_steam_cef_grant_n);
    assert(!virtual_depth);
    assert(!pthread_mutex_destroy(&virtual_mutex));
    puts("PASS: Build 87 Fix C enforces 2000 ms, keeps failed releases tracked, excludes concurrent Wine allocation during cage re-hold, and reports failed re-hold consistently");
    return 0;
}
''')
    fix_c_bin = folder / 'test_fix_c'
    subprocess.run([
        'xcrun', 'clang', '-std=gnu11', '-Wall', '-Wextra', '-Werror', '-pthread',
        '-DWINE_IOS=1', '-fsanitize=address,undefined', str(fix_c_c), '-o', str(fix_c_bin)
    ], check=True)
    subprocess.run([str(fix_c_bin)], check=True)

print('PASS: all Build 87 VA & lifecycle regression checks passed')
