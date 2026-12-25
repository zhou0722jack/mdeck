#!/usr/bin/env python3
"""Host verification for dead-child private-view MADV_FREE reclamation."""
from pathlib import Path
import os
import sys
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
NATIVE = ROOT / "build/ntdll-unix"
WINE_SRC = ROOT / "wine"
WINE_BUILD = WINE_SRC / "build-macos"

virtual = (NATIVE / "virtual_ios.c").read_text()
loader = (NATIVE / "loader_ios.c").read_text()
build_sh = (NATIVE / "build.sh").read_text()

# 1. Static source & wiring checks
assert "void         *owner_peb;" in virtual
assert "uint32_t      owner_gen;" in virtual
assert "#define IOS_VIEW_DEAD_ADVISED 0x10" in virtual
assert "#define IOS_VIEW_JIT_ALIASED  0x20" in virtual
assert "#define IOS_VIEW_THREAD_STACK 0x40" in virtual
assert "#define IOS_VIEW_TEB 0x80" in virtual
assert "ios_dead_reclaim_current_owner( &view->owner_peb, &view->owner_gen );" in virtual
assert "new_view->owner_peb = view->owner_peb;" in virtual
assert "new_view->owner_gen = view->owner_gen;" in virtual
assert "av->ios_flags |= IOS_VIEW_JIT_ALIASED;" in virtual

# Verify virtual_alloc_thread_stack marks thread stack views with IOS_VIEW_THREAD_STACK
stack_fn_start = virtual.index("NTSTATUS virtual_alloc_thread_stack(")
stack_fn_end = virtual.index("\n}\n", stack_fn_start)
stack_fn = virtual[stack_fn_start:stack_fn_end]
assert stack_fn.index("map_view(") < stack_fn.index("view->ios_flags |= IOS_VIEW_THREAD_STACK;")
for signature in ("struct thread_data *virtual_alloc_first_thread_data(", "NTSTATUS virtual_alloc_teb("):
    start = virtual.index(signature)
    fn = virtual[start:virtual.index("\n}\n", start)]
    assert "teb_view->ios_flags |= IOS_VIEW_TEB;" in fn
    assert fn.index("server_enter_uninterrupted_section( &virtual_mutex") < fn.index(
        "teb_view->ios_flags |= IOS_VIEW_TEB;"
    ) < fn.index("server_leave_uninterrupted_section( &virtual_mutex", fn.index(
        "teb_view->ios_flags |= IOS_VIEW_TEB;"
    ))
assert virtual.count("madeira_proc_qos_cef_note_alloc_fail(") == 4  # 2 extern decls + 2 calls
assert virtual.count("ios_steam_cef_allocation_result(getenv(") == 2

# Lock-ordering invariant: enqueue/sweep at end of ios_jit_reclaim_process runs AFTER ios_pool_lock unlock
reclaim_fn_start = virtual.index("void ios_jit_reclaim_process( void *peb )")
reclaim_fn_end = virtual.index("\n}\n", reclaim_fn_start)
reclaim_fn = virtual[reclaim_fn_start:reclaim_fn_end]
assert reclaim_fn.rindex("pthread_mutex_unlock( &ios_pool_lock );") < reclaim_fn.rindex(
    "ios_dead_reclaim_on_process_exit( peb );"
)

# Check loader_ios.c PEB registration sites
start_main_start = loader.index("static void start_main_thread(void)")
start_main_end = loader.index("\n}\n", start_main_start)
start_main = loader[start_main_start:start_main_end]
assert start_main.index("unix_init_startup_info();") < start_main.index(
    "ios_dead_reclaim_register_peb( peb, 1 );"
)

child_main_start = loader.index("DECLSPEC_EXPORT void wine_ios_child_main(")
child_main_end = loader.index("\n}\n", child_main_start)
child_main = loader[child_main_start:child_main_end]
assert child_main.index("ios_register_proc_ident( child_peb, &main_image_info );") < child_main.index(
    "ios_dead_reclaim_register_peb( child_peb, 0 );"
)

# Check build.sh symbol verification list
for sym in (
    "madeira_proc_qos_has_active_game",
    "madeira_proc_qos_cef_note_alloc_fail",
    "madeira_proc_qos_cef_note_exit",
    "madeira_proc_qos_cef_spawn_blocked",
    "ios_dead_reclaim_register_peb",
):
    assert sym in build_sh, f"build.sh missing symbol verification for {sym}"

# Check MADEIRA_DEAD_CHILD_RECLAIM has an inline trailing comment for gen-config-catalog.py
m_env = re.search(r'getenv\(\s*"MADEIRA_DEAD_CHILD_RECLAIM"\s*\).*?/\*.*?\*/', virtual)
assert m_env is not None, "MADEIRA_DEAD_CHILD_RECLAIM must carry an inline comment for gen-config-catalog.py"

# Extract production dead-reclaim core directly from virtual_ios.c
begin_marker = "/* BEGIN_IOS_DEAD_RECLAIM_CORE */"
end_marker = "/* END_IOS_DEAD_RECLAIM_CORE */"
core = virtual[virtual.index(begin_marker) + len(begin_marker):virtual.index(end_marker)]

begin = virtual.index('static struct thread_data *ios_map_thread_data(void)')
map_thread = virtual[begin:virtual.index('\n}\n', begin)+3]
begin = virtual.index("static void ios_dead_reclaim_flush_batch(")
flush = virtual[begin:virtual.index("\n}\n", begin) + 3]
# Exercise the actual diagnostic predicate separately from the conservative
# exclusion of processed views from further reclaim and swap operations.
diagnostic = next(line.strip() for line in virtual.splitlines() if "fl |= CS_VF_DEAD_ADVISED;" in line)
view_flags = "\n".join(line for line in virtual.splitlines() if line.startswith("#define IOS_VIEW_"))
HARNESS = r'''
#include <assert.h>
#include <pthread.h>
#include <sched.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>

typedef unsigned char BYTE;

#define IOS_POOL_REUSE_GRACE_SEC 3

#define VPROT_READ             0x01
#define VPROT_WRITE            0x02
#define VPROT_EXEC             0x04
#define VPROT_COMMITTED        0x20
#define VPROT_ARM64EC          0x0100
#define VPROT_SYSTEM           0x0200
#define VPROT_PLACEHOLDER      0x0400
#define VPROT_FREE_PLACEHOLDER 0x0800

#define SEC_FILE    0x00800000
#define SEC_IMAGE   0x01000000
#define SEC_RESERVE 0x04000000
#define SEC_COMMIT  0x08000000

''' + view_flags + r'''

struct file_view
{
    void         *base;
    size_t        size;
    unsigned int  protect;
    unsigned int  ios_flags;
    void         *owner_peb;
    uint32_t      owner_gen;
};

static inline int is_view_valloc( const struct file_view *view )
{
    return !(view->protect & (SEC_FILE | SEC_RESERVE | SEC_COMMIT));
}

''' + core + r'''
typedef size_t SIZE_T;
static const size_t signal_stack_mask = 65535, kernel_stack_size = 1048576;
static const uintptr_t limit_4g = 1ull<<32;
static struct file_view allocated;
static int allocation_failure;
static int map_view(struct file_view **v, void *base, size_t size, int kind, unsigned prot, uintptr_t low, uintptr_t high, uintptr_t align) {
    assert(!base && !kind && !align && !high && low==limit_4g && size==65536+kernel_stack_size);
    if (allocation_failure) return -1;
    allocated.protect=prot; allocated.size=size; *v=&allocated; return 0;
}
#define WINE_IOS 1
#define VIRTUAL_DEBUG_DUMP_VIEW(v) ((void)(v))
static struct thread_data *init_thread_data(void *base) { return (struct thread_data *)base; }
''' + map_thread + r'''

static void reset_state( void )
{
    ios_initial_session_peb = NULL;
    ios_dead_next_gen = 1;
    memset( ios_dead_peb_map, 0, sizeof(ios_dead_peb_map) );
    memset( ios_dead_pending, 0, sizeof(ios_dead_pending) );
    ios_dead_pending_count = 0;
    ios_dead_last_sweep = 0;
}

/* Mock page table & madvise recorder for run-coalescing tests */
#define TEST_PAGES 64  /* 64 * 4 KB = 256 KB */
static char *test_view_base;
static BYTE test_vprots[TEST_PAGES];
static size_t test_host_step = 4096;

static BYTE mock_get_page_vprot( const void *addr )
{
    size_t idx = (size_t)((const char *)addr - test_view_base) / 4096;
    assert( idx < TEST_PAGES );
    return test_vprots[idx];
}

static BYTE mock_get_host_page_vprot( const void *addr )
{
    size_t idx = (size_t)((const char *)addr - test_view_base) / 4096;
    size_t group = test_host_step / 4096;
    size_t base_idx = (idx / group) * group;
    BYTE u = 0;
    size_t i;
    for (i = 0; i < group && base_idx + i < TEST_PAGES; i++)
        u |= test_vprots[base_idx + i];
    return u;
}

struct advise_rec { void *addr; size_t len; int advice; };
static struct advise_rec advise_log[32];
static int advise_log_n;
static int mock_advise_fail;

static int mock_madvise( void *addr, size_t len, int advice )
{
    assert( advise_log_n < 32 );
    advise_log[advise_log_n].addr   = addr;
    advise_log[advise_log_n].len    = len;
    advise_log[advise_log_n].advice = advice;
    advise_log_n++;
    return mock_advise_fail ? -1 : 0;
}

#define page_size 4096
#define host_page_size test_host_step
#define get_page_vprot mock_get_page_vprot
#define get_host_page_vprot mock_get_host_page_vprot
#define madvise mock_madvise
''' + flush + r'''
#undef madvise
#undef get_host_page_vprot
#undef get_page_vprot
#undef host_page_size
#undef page_size

static int reported_advice( const struct file_view *nv )
{
    enum { CS_VF_DEAD_ADVISED = 1 };
    unsigned char fl = 0;
    ''' + diagnostic + r'''
    return !!fl;
}

static void test_batch_accounting(void)
{
    static struct ios_dead_futex_queue queues[IOS_DEAD_FUTEX_BUCKETS] __attribute__((aligned(128)));
    struct file_view view = { .base = (void *)0x7200000000ULL, .size = TEST_PAGES * 4096 };
    struct file_view *views[] = { &view };
    struct ios_dead_range range = { (uintptr_t)view.base, (uintptr_t)view.base + view.size };
    unsigned int count = 0, unlinked = 0;
    uint64_t bytes = 0;

    test_view_base = view.base;
    test_host_step = 16384;
    memset(test_vprots, VPROT_COMMITTED | VPROT_WRITE, sizeof(test_vprots));
    advise_log_n = 0;
    queues[0].lock = -1;
    ios_dead_reclaim_flush_batch(queues, views, &range, 1, &count, &bytes, &unlinked);
    assert(!view.ios_flags && !reported_advice(&view) && !advise_log_n && !count && !bytes);
    queues[0].lock = 0;

    mock_advise_fail = 1;
    ios_dead_reclaim_flush_batch(queues, views, &range, 1, &count, &bytes, &unlinked);
    assert(advise_log_n == 1 && !count && !bytes && !unlinked);
    assert((view.ios_flags & IOS_VIEW_DEAD_ADVISED) && !reported_advice(&view));

    mock_advise_fail = 0;
    view.ios_flags = 0;
    memset(test_vprots, 0, sizeof(test_vprots));
    ios_dead_reclaim_flush_batch(queues, views, &range, 1, &count, &bytes, &unlinked);
    assert(advise_log_n == 1 && !count && !bytes && !reported_advice(&view));

    view.ios_flags = 0;
    memset(test_vprots, VPROT_COMMITTED | VPROT_WRITE, sizeof(test_vprots));
    ios_dead_reclaim_flush_batch(queues, views, &range, 1, &count, &bytes, &unlinked);
    assert(advise_log_n == 2 && count == 1 && bytes == view.size && !unlinked);
    assert((view.ios_flags & IOS_VIEW_DEAD_ADVISED) && reported_advice(&view));
    puts("PASS: busy, failed, empty and successful reclaim batch accounting");
}

static void test_initial_peb_and_grace_period( void )
{
    void *init_peb = (void *)0x100000;
    void *child1   = (void *)0x200000;
    void *child2   = (void *)0x300000;
    uint32_t g_init = 0, g1 = 0, g2 = 0;
    struct ios_dead_pending_entry out[8];
    int popped;

    reset_state();
    ios_dead_reclaim_register_peb( init_peb, 1 );
    ios_dead_reclaim_register_peb( child1, 0 );
    ios_dead_reclaim_register_peb( child2, 0 );
    ios_dead_reclaim_lookup_peb( init_peb, &g_init );
    ios_dead_reclaim_lookup_peb( child1, &g1 );
    ios_dead_reclaim_lookup_peb( child2, &g2 );
    assert( g_init != 0 && g1 > g_init && g2 > g1 );

    /* Initial session PEB must NEVER be enqueued */
    ios_dead_reclaim_enqueue_at( init_peb, 100 );
    assert( ios_dead_pending_count == 0 );

    /* Unregistered / NULL PEB must NEVER be enqueued */
    ios_dead_reclaim_enqueue_at( NULL, 100 );
    ios_dead_reclaim_enqueue_at( (void *)0xdeadbeef, 100 );
    assert( ios_dead_pending_count == 0 );

    /* Child 1 dies at t=100, Child 2 dies at t=102 */
    ios_dead_reclaim_enqueue_at( child1, 100 );
    assert( ios_dead_pending_count == 1 );
    /* Duplicate enqueue while already dead must be ignored */
    ios_dead_reclaim_enqueue_at( child1, 101 );
    assert( ios_dead_pending_count == 1 );

    ios_dead_reclaim_enqueue_at( child2, 102 );
    assert( ios_dead_pending_count == 2 );

    /* Clock step backward & pre-grace checks: nothing matures */
    assert( ios_dead_reclaim_pop_matured( 99, out, 8 ) == 0 );
    assert( ios_dead_reclaim_pop_matured( 100, out, 8 ) == 0 );
    assert( ios_dead_reclaim_pop_matured( 102, out, 8 ) == 0 );
    assert( ios_dead_pending_count == 2 );

    /* At t=103: child1 matures (103 - 100 >= 3), child2 still in grace (103 - 102 < 3) */
    popped = ios_dead_reclaim_pop_matured( 103, out, 8 );
    assert( popped == 1 );
    assert( out[0].peb == child1 && out[0].gen == g1 );
    assert( ios_dead_pending_count == 1 );

    /* At t=105: child2 matures */
    popped = ios_dead_reclaim_pop_matured( 105, out, 8 );
    assert( popped == 1 );
    assert( out[0].peb == child2 && out[0].gen == g2 );
    assert( ios_dead_pending_count == 0 );
}

static void test_peb_aba_and_map_eviction( void )
{
    void *init_peb = (void *)0x100000;
    void *reused   = (void *)0x200000;
    uint32_t g1 = 0, g2 = 0, g_check = 0;
    struct ios_dead_pending_entry out[8];
    struct file_view v_old, v_new;
    int i;

    reset_state();
    ios_dead_reclaim_register_peb( init_peb, 1 );
    ios_dead_reclaim_register_peb( reused, 0 );
    ios_dead_reclaim_lookup_peb( reused, &g1 );
    assert( g1 != 0 );

    /* Child A dies at t=200 -> enters pending queue; dead slot must return gen=0
     * so any view created on a reused PEB VA before register_peb() is never stamped with g1. */
    ios_dead_reclaim_enqueue_at( reused, 200 );
    assert( ios_dead_pending_count == 1 );
    g_check = 0xdeadbeefu;
    ios_dead_reclaim_lookup_peb( reused, &g_check );
    assert( g_check == 0 );

    /* Child B starts at t=201 reusing the EXACT same PEB VA */
    ios_dead_reclaim_register_peb( reused, 0 );
    ios_dead_reclaim_lookup_peb( reused, &g2 );
    assert( g2 > g1 );
    /* Stale pending entry for reused PEB MUST be cancelled */
    assert( ios_dead_pending_count == 0 );
    assert( ios_dead_reclaim_pop_matured( 300, out, 8 ) == 0 );

    /* Even if a sweep had already popped (reused, g1), Child B's views (reused, g2) are rejected */
    memset( &v_old, 0, sizeof(v_old) );
    v_old.base = (void *)0x7050000000ULL;
    v_old.size = 512 * 1024;
    v_old.protect = VPROT_READ | VPROT_WRITE | VPROT_COMMITTED;
    v_old.owner_peb = reused;
    v_old.owner_gen = g1;

    v_new = v_old;
    v_new.owner_gen = g2;

    assert( ios_dead_reclaim_view_eligible( &v_old, reused, g1, NULL, 0, 0, 0, 0, 0, 0 ) == 1 );
    assert( ios_dead_reclaim_view_eligible( &v_new, reused, g1, NULL, 0, 0, 0, 0, 0, 0 ) == 0 );
    assert( ios_dead_reclaim_view_eligible( &v_old, reused, g2, NULL, 0, 0, 0, 0, 0, 0 ) == 0 );

    /* Saturate 64-slot PEB map with 80 children; initial session PEB must NEVER be evicted */
    for (i = 0; i < 80; i++)
    {
        void *p = (void *)(uintptr_t)(0x400000 + (uintptr_t)i * 0x10000);
        ios_dead_reclaim_register_peb( p, 0 );
        if (i < 40) ios_dead_reclaim_enqueue_at( p, 400 + i );
    }
    ios_dead_reclaim_lookup_peb( init_peb, &g_check );
    assert( g_check == 1 );
    ios_dead_reclaim_enqueue_at( init_peb, 500 );
    /* Initial PEB still protected even after saturation */
    for (i = 0; i < ios_dead_pending_count; i++)
        assert( ios_dead_pending[i].peb != init_peb );
}

static void test_eligibility_and_jit_pool_exclusion( void )
{
    void *dead_peb  = (void *)0x200000;
    void *other_peb = (void *)0x300000;
    uint32_t dead_gen = 7;
    struct file_view ec_view;
    struct file_view v, t;

    const uintptr_t rx       = 0x110000000ULL;
    const uintptr_t rw       = 0x210000000ULL;
    const size_t    pool_sz  = 0x20000000ULL;  /* 512 MB */
    const uintptr_t low_rx   = 0x100000000ULL;
    const uintptr_t low_rw   = 0x200000000ULL;
    const size_t    low_sz   = 0x08000000ULL;  /* 128 MB */

    memset( &ec_view, 0, sizeof(ec_view) );
    memset( &v, 0, sizeof(v) );
    v.base      = (void *)0x7100000000ULL;
    v.size      = 256 * 1024;
    v.protect   = VPROT_READ | VPROT_WRITE | VPROT_COMMITTED;
    v.ios_flags = 0;
    v.owner_peb = dead_peb;
    v.owner_gen = dead_gen;

    /* Baseline valid view */
    assert( ios_dead_reclaim_view_eligible( &v, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) == 1 );

    /* Wine 11.22 maps the signal and kernel stacks together, separately
     * from the TEB. That mapping must remain protected through reaping. */
    allocated = v;
    allocation_failure = 1;
    assert(!ios_map_thread_data());
    allocation_failure = 0;
    assert(ios_map_thread_data() == v.base);
    assert(allocated.ios_flags & IOS_VIEW_THREAD_STACK);
    assert(!ios_dead_reclaim_view_eligible(&allocated, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz));
    allocated.ios_flags &= ~IOS_VIEW_THREAD_STACK;
    assert(ios_dead_reclaim_view_eligible(&allocated, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz));

    /* Owner mismatch & zero gen & ec_view */
    t = v; t.owner_peb = other_peb;
    assert( !ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );
    t = v; t.owner_gen = dead_gen + 1;
    assert( !ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );
    t = v; t.owner_gen = 0;
    assert( !ios_dead_reclaim_view_eligible( &t, dead_peb, 0, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );
    assert( !ios_dead_reclaim_view_eligible( &v, dead_peb, dead_gen, &v, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );

    /* Non-valloc section flags */
    {
        unsigned int bad_sec[] = { SEC_FILE, SEC_RESERVE, SEC_COMMIT, SEC_IMAGE };
        size_t i;
        for (i = 0; i < sizeof(bad_sec) / sizeof(bad_sec[0]); i++)
        {
            t = v; t.protect |= bad_sec[i];
            assert( !ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );
        }
    }

    /* Forbidden protect flags */
    {
        unsigned int bad_prot[] = {
            VPROT_SYSTEM, VPROT_PLACEHOLDER, VPROT_FREE_PLACEHOLDER, VPROT_EXEC, VPROT_ARM64EC
        };
        size_t i;
        for (i = 0; i < sizeof(bad_prot) / sizeof(bad_prot[0]); i++)
        {
            t = v; t.protect |= bad_prot[i];
            assert( !ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );
        }
    }

    /* Forbidden ios_flags */
    {
        unsigned int bad_flags[] = {
            IOS_VIEW_QUARANTINED, IOS_VIEW_WOW_CPU, IOS_VIEW_DEAD_ADVISED,
            IOS_VIEW_JIT_ALIASED, IOS_VIEW_THREAD_STACK, IOS_VIEW_TEB
        };
        size_t i;
        for (i = 0; i < sizeof(bad_flags) / sizeof(bad_flags[0]); i++)
        {
            t = v; t.ios_flags |= bad_flags[i];
            assert( !ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );
        }
    }

    /* Minimum size 256 KB */
    t = v; t.size = 256 * 1024 - 4096;
    assert( !ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );
    t = v; t.size = 256 * 1024;
    assert( ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) == 1 );

    /* ml87 hard rule: JIT pool RX, RW, Region C RX, Region C RW, and RW gap overlap exclusion */
    /* Inside RX */
    t = v; t.base = (void *)(rx + 0x100000);
    assert( !ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );
    /* Straddling RX start */
    t = v; t.base = (void *)(rx - 0x20000); t.size = 256 * 1024;
    assert( !ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );
    /* Straddling RX end */
    t = v; t.base = (void *)(rx + pool_sz - 0x10000); t.size = 256 * 1024;
    assert( !ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );
    /* Inside RW */
    t = v; t.base = (void *)(rw + 0x100000);
    assert( !ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );
    /* Straddling RW start */
    t = v; t.base = (void *)(rw - 0x10000); t.size = 256 * 1024;
    assert( !ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );
    /* Inside Region C RX */
    t = v; t.base = (void *)(low_rx + 0x40000);
    assert( !ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );
    /* Inside Region C RW */
    t = v; t.base = (void *)(low_rw + 0x40000);
    assert( !ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );
    /* Inside Region C RW-to-main-RW reservation gap */
    t = v; t.base = (void *)(low_rw + low_sz + 0x40000);
    assert( !ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) );

    /* Immediately adjacent outside RX (off-by-one boundary check) -> allowed */
    t = v; t.base = (void *)(rx - 256 * 1024); t.size = 256 * 1024;
    assert( ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) == 1 );
    t = v; t.base = (void *)(rx + pool_sz); t.size = 256 * 1024;
    assert( ios_dead_reclaim_view_eligible( &t, dead_peb, dead_gen, &ec_view, rx, rw, pool_sz, low_rx, low_rw, low_sz ) == 1 );
}

static void test_run_coalescing_and_host_page_exec_guard( void )
{
    size_t got;
    int i;

    test_view_base = (char *)0x7200000000ULL;

    /* Case 1: all uncommitted -> 0 madvise calls */
    memset( test_vprots, 0, sizeof(test_vprots) );
    advise_log_n = 0;
    mock_advise_fail = 0;
    test_host_step = 4096;
    got = ios_dead_reclaim_advise_runs( test_view_base, TEST_PAGES * 4096, 4096, 4096,
                                        mock_get_page_vprot, mock_get_host_page_vprot, mock_madvise );
    assert( got == 0 && advise_log_n == 0 );

    /* Case 2: two committed non-exec runs + one exec page splitting a run + trailing run (4 KB host) */
    memset( test_vprots, 0, sizeof(test_vprots) );
    for (i = 4; i < 12; i++) test_vprots[i] = VPROT_COMMITTED | VPROT_READ | VPROT_WRITE;
    test_vprots[8] = VPROT_COMMITTED | VPROT_READ | VPROT_EXEC; /* splits [4..12) into [4..8) and [9..12) */
    for (i = 60; i < 64; i++) test_vprots[i] = VPROT_COMMITTED | VPROT_READ | VPROT_WRITE; /* trailing run */

    advise_log_n = 0;
    got = ios_dead_reclaim_advise_runs( test_view_base, TEST_PAGES * 4096, 4096, 4096,
                                        mock_get_page_vprot, mock_get_host_page_vprot, mock_madvise );
    assert( advise_log_n == 3 );
    assert( advise_log[0].addr == test_view_base + 4 * 4096 && advise_log[0].len == 4 * 4096 && advise_log[0].advice == MADV_FREE );
    assert( advise_log[1].addr == test_view_base + 9 * 4096 && advise_log[1].len == 3 * 4096 && advise_log[1].advice == MADV_FREE );
    assert( advise_log[2].addr == test_view_base + 60 * 4096 && advise_log[2].len == 4 * 4096 && advise_log[2].advice == MADV_FREE );
    assert( got == 11 * 4096 );

    /* Case 3: 16 KB iOS host-page exec safety — page 8 is VPROT_EXEC inside host page [8..12).
     * Pages 9, 10, 11 MUST ALSO be skipped so Darwin 16 KB madvise rounding cannot touch page 8! */
    advise_log_n = 0;
    test_host_step = 16384;
    got = ios_dead_reclaim_advise_runs( test_view_base, TEST_PAGES * 4096, 4096, 16384,
                                        mock_get_page_vprot, mock_get_host_page_vprot, mock_madvise );
    assert( advise_log_n == 2 );
    assert( advise_log[0].addr == test_view_base + 4 * 4096 && advise_log[0].len == 4 * 4096 && advise_log[0].advice == MADV_FREE );
    assert( advise_log[1].addr == test_view_base + 60 * 4096 && advise_log[1].len == 4 * 4096 && advise_log[1].advice == MADV_FREE );
    assert( got == 8 * 4096 );

    /* Case 4: madvise failure does not count toward advised bytes */
    advise_log_n = 0;
    mock_advise_fail = 1;
    got = ios_dead_reclaim_advise_runs( test_view_base, TEST_PAGES * 4096, 4096, 16384,
                                        mock_get_page_vprot, mock_get_host_page_vprot, mock_madvise );
    assert( advise_log_n == 2 && got == 0 );
    mock_advise_fail = 0;
}

static void futex_list_init( struct ios_dead_futex_queue *q )
{
    q->list.next = &q->list;
    q->list.prev = &q->list;
}

static void futex_list_push_tail( struct ios_dead_futex_queue *q, struct ios_dead_futex_entry *e )
{
    struct ios_dead_list_link *tail = (struct ios_dead_list_link *)q->list.prev;
    e->list.next = &q->list;
    e->list.prev = tail;
    tail->next = &e->list;
    q->list.prev = &e->list;
}

static void test_futex_queue_unlink( void )
{
    static struct ios_dead_futex_queue queues[IOS_DEAD_FUTEX_BUCKETS] __attribute__((aligned(128)));
    /* Separate buffers simulating dead vs live stack/heap views */
    static struct ios_dead_futex_entry dead_buf[4];
    static struct ios_dead_futex_entry live_buf[4];
    struct ios_dead_range dead_ranges[1];
    unsigned int unlinked = 99;
    int rc;
    int sentinel_a = 1, sentinel_b = 2, sentinel_c = 3;

    dead_ranges[0].base = (uintptr_t)&dead_buf[0];
    dead_ranges[0].end  = (uintptr_t)&dead_buf[4];

    /* 1. All-zero (NULL-initialized) and empty self-linked buckets */
    memset( queues, 0, sizeof(queues) );
    futex_list_init( &queues[0] );
    rc = ios_dead_reclaim_unlink_futex_ranges( queues, dead_ranges, 1, &unlinked );
    assert( rc == 0 && unlinked == 0 );
    assert( queues[0].list.next == &queues[0].list && queues[0].list.prev == &queues[0].list );
    assert( queues[0].lock == 0 && queues[1].lock == 0 );

    /* 2. Mixed live & dead nodes in bucket 7: [head <-> live0 <-> dead0 <-> dead1 <-> live1 <-> head]
     *    Plus single dead-only node in bucket 42 with waiters == 0 (must not underflow). */
    memset( dead_buf, 0, sizeof(dead_buf) );
    memset( live_buf, 0, sizeof(live_buf) );
    futex_list_init( &queues[7] );
    live_buf[0].addr = &sentinel_a; live_buf[0].tid = 0x100;
    dead_buf[0].addr = &sentinel_b; dead_buf[0].tid = 0x200;
    dead_buf[1].addr = &sentinel_c; dead_buf[1].tid = 0x204;
    live_buf[1].addr = &sentinel_a; live_buf[1].tid = 0x104;
    futex_list_push_tail( &queues[7], &live_buf[0] );
    futex_list_push_tail( &queues[7], &dead_buf[0] );
    futex_list_push_tail( &queues[7], &dead_buf[1] );
    futex_list_push_tail( &queues[7], &live_buf[1] );
    queues[7].waiters = 4;

    futex_list_init( &queues[42] );
    dead_buf[2].addr = &sentinel_b; dead_buf[2].tid = 0x208;
    futex_list_push_tail( &queues[42], &dead_buf[2] );
    queues[42].waiters = 0;

    rc = ios_dead_reclaim_unlink_futex_ranges( queues, dead_ranges, 1, &unlinked );
    assert( rc == 0 && unlinked == 3 );

    /* Verify bucket 7 kept live0 <-> live1 intact and decremented waiters 4 -> 2 */
    assert( queues[7].lock == 0 );
    assert( queues[7].waiters == 2 );
    assert( queues[7].list.next == &live_buf[0].list );
    assert( live_buf[0].list.prev == &queues[7].list );
    assert( live_buf[0].list.next == &live_buf[1].list );
    assert( live_buf[1].list.prev == &live_buf[0].list );
    assert( live_buf[1].list.next == &queues[7].list );
    assert( queues[7].list.prev == &live_buf[1].list );
    assert( live_buf[0].addr == &sentinel_a && live_buf[1].addr == &sentinel_a );

    /* Dead nodes must have addr cleared so any hypothetical late wake skips list_remove */
    assert( dead_buf[0].addr == NULL && dead_buf[0].list.next == NULL && dead_buf[0].list.prev == NULL );
    assert( dead_buf[1].addr == NULL && dead_buf[1].list.next == NULL && dead_buf[1].list.prev == NULL );

    /* Bucket 42 must be cleanly empty with waiters still 0 (no underflow) */
    assert( queues[42].lock == 0 && queues[42].waiters == 0 );
    assert( queues[42].list.next == &queues[42].list && queues[42].list.prev == &queues[42].list );
    assert( dead_buf[2].addr == NULL );

    /* 3. Corrupt node (prev == NULL) must stop walking that bucket cleanly without crashing */
    futex_list_init( &queues[99] );
    dead_buf[3].list.next = &queues[99].list;
    dead_buf[3].list.prev = NULL;
    dead_buf[3].addr = &sentinel_c;
    queues[99].list.next = &dead_buf[3].list;
    queues[99].list.prev = &dead_buf[3].list;
    rc = ios_dead_reclaim_unlink_futex_ranges( queues, dead_ranges, 1, &unlinked );
    assert( rc == 0 && unlinked == 0 );
    assert( queues[99].lock == 0 );
    queues[99].list.next = NULL;
    queues[99].list.prev = NULL;

    /* 4. Contended bucket (lock == -1 held): bounded trylock MUST abort and return -1 (fail-closed)
     *    without unlocking the held bucket or touching its entries! */
    futex_list_init( &queues[120] );
    dead_buf[0].addr = &sentinel_b;
    futex_list_push_tail( &queues[120], &dead_buf[0] );
    queues[120].waiters = 1;
    queues[120].lock = -1;

    rc = ios_dead_reclaim_unlink_futex_ranges( queues, dead_ranges, 1, &unlinked );
    assert( rc == -1 );
    assert( queues[120].lock == -1 );
    assert( queues[120].waiters == 1 );
    assert( dead_buf[0].addr == &sentinel_b );
    queues[120].lock = 0;
}

int main( int argc, char **argv )
{
    if (argc == 2 && strcmp( argv[1], "--check-env" ) == 0)
    {
        printf( "%d\n", ios_dead_reclaim_enabled() );
        return 0;
    }
    test_initial_peb_and_grace_period();
    test_peb_aba_and_map_eviction();
    test_eligibility_and_jit_pool_exclusion();
    test_run_coalescing_and_host_page_exec_guard();
    test_futex_queue_unlink();
    test_batch_accounting();
    printf( "PASS: dead-reclaim core unit tests\n" );
    return 0;
}
'''

portable = sys.argv[1:] == ["--portable"]
with tempfile.TemporaryDirectory(prefix="mdeck-dead-reclaim-") as temporary:
    folder = Path(temporary)
    harness_c = folder / "dead_reclaim_test.c"
    harness_bin = folder / "dead_reclaim_test"
    harness_c.write_text(HARNESS)

    subprocess.run(
        [
            *([os.environ.get("CC", "cc")] if portable else ["xcrun", "clang"]), "-std=gnu11", "-Wall", "-Wextra", "-Werror", "-pthread",
            "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
            str(harness_c), "-o", str(harness_bin),
        ],
        check=True,
    )
    subprocess.run([str(harness_bin)], check=True, timeout=15)

    # Verify MADEIRA_DEAD_CHILD_RECLAIM default=1, 0=disabled, 1=enabled
    for val, expected in [(None, "1"), ("0", "0"), ("1", "1")]:
        env = dict(os.environ)
        if val is None:
            env.pop("MADEIRA_DEAD_CHILD_RECLAIM", None)
        else:
            env["MADEIRA_DEAD_CHILD_RECLAIM"] = val
        out = subprocess.check_output([str(harness_bin), "--check-env"], env=env, text=True).strip()
        assert out == expected, f"MADEIRA_DEAD_CHILD_RECLAIM={val!r}: expected {expected}, got {out}"
    print("PASS: MADEIRA_DEAD_CHILD_RECLAIM gating (unset=1, 0=0, 1=1)")

    if portable:
        print("PASS: portable reclaimer and thread-data exclusions. iPhoneOS objects and symbols require the default Xcode check.")
        sys.exit(0)

    # 3. Compile real virtual_ios.c and loader_ios.c for iPhoneOS arm64 into /tmp (never touching libntdll_unix.a)
    ios_env = dict(os.environ)
    def locate_iphoneos_sdk(env_dict):
        res = subprocess.run(
            ["xcrun", "--sdk", "iphoneos", "--show-sdk-path"],
            env=env_dict, capture_output=True, text=True,
        )
        return res.stdout.strip() if res.returncode == 0 else None

    sdk = locate_iphoneos_sdk(ios_env)
    if not sdk:
        for cand in (
            "/Applications/Xcode.app/Contents/Developer",
            "/Applications/Xcode-beta.app/Contents/Developer",
        ):
            if os.path.isdir(cand):
                trial = dict(ios_env, DEVELOPER_DIR=cand)
                sdk = locate_iphoneos_sdk(trial)
                if sdk:
                    ios_env = trial
                    break
    assert sdk, "Could not locate iPhoneOS SDK via xcrun"

    common_flags = [
        "xcrun", "-sdk", "iphoneos", "clang",
        "-arch", "arm64", "-isysroot", sdk, "-miphoneos-version-min=17.0",
        "-O2", "-fPIC", "-fvisibility=hidden", "-fno-stack-protector", "-fno-strict-aliasing",
        "-Wno-implicit-function-declaration", "-Wno-int-conversion",
        "-include", str(WINE_BUILD / "include/config.h"),
        "-include", str(NATIVE / "shims/wine_ios_exit.h"),
        "-I" + str(NATIVE / "shims"),
        "-I" + str(ROOT / "build/madsync"),
        "-DHAVE_LINUX_NTSYNC_H=1",
        "-I" + str(WINE_BUILD / "dlls/ntdll"),
        "-I" + str(WINE_SRC / "dlls/ntdll"),
        "-I" + str(WINE_SRC / "dlls/ntdll/unix"),
        "-I" + str(WINE_BUILD / "include"),
        "-I" + str(WINE_SRC / "include"),
        "-D__WINESRC__", "-DLTC_NO_PROTOTYPES", "-DLTC_SOURCE", "-D_NTSYSTEM_",
        "-D_ACRTIMP=", "-DWINBASEAPI=",
        '-DBINDIR="/usr/local/bin"', '-DLIBDIR="/usr/local/lib"',
        '-DDATADIR="/usr/local/share"', '-DSYSTEMDLLPATH=""',
        "-DWINE_UNIX_LIB", "-DWINE_IOS=1",
        "-Dget_thread_context=ntdll_get_thread_context",
        "-Dset_thread_context=ntdll_set_thread_context",
    ]
    virtual_o = folder / "virtual.o"
    loader_o = folder / "loader.o"
    subprocess.run(common_flags + ["-c", str(NATIVE / "virtual_ios.c"), "-o", str(virtual_o)], env=ios_env, check=True)
    subprocess.run(common_flags + ["-c", str(NATIVE / "loader_ios.c"), "-o", str(loader_o)], env=ios_env, check=True)

    # Confirm ios_dead_reclaim_register_peb is defined in virtual.o and referenced by loader.o
    virtual_syms = subprocess.check_output(["xcrun", "nm", "-gU", str(virtual_o)], env=ios_env, text=True)
    assert re.search(r"\s_ios_dead_reclaim_register_peb$", virtual_syms, re.M), (
        "virtual.o did not export _ios_dead_reclaim_register_peb"
    )
    loader_undefs = subprocess.check_output(["xcrun", "nm", "-u", str(loader_o)], env=ios_env, text=True)
    assert re.search(r"^_ios_dead_reclaim_register_peb$", loader_undefs, re.M), (
        "loader.o did not reference _ios_dead_reclaim_register_peb"
    )
    virtual_undefs = subprocess.check_output(["xcrun", "nm", "-u", str(virtual_o)], env=ios_env, text=True)
    assert re.search(r"^_madeira_proc_qos_cef_note_alloc_fail$", virtual_undefs, re.M), (
        "virtual.o did not reference _madeira_proc_qos_cef_note_alloc_fail"
    )
    assert re.search(r"^_ios_get_shared_futex_queues$", virtual_undefs, re.M), (
        "virtual.o did not reference _ios_get_shared_futex_queues"
    )
    print("PASS: virtual_ios.c and loader_ios.c compile cleanly for iPhoneOS arm64 with verified symbols")

print("PASS: all dead-reclaim checks succeeded")
