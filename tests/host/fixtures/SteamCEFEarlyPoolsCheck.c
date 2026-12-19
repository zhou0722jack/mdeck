#include <assert.h>
#include <errno.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <pthread.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include "steam_cef_pools.h"

static const uint64_t pool = 16ull << 30, guard = 0x10000;
static const char run[] = "00000000-0000-4000-8000-000000000011";
static uint16_t helper[160];
static size_t chars;
struct range { uint64_t base, size; int owned, adopted; };
struct model {
    struct range ranges[16];
    unsigned count, calls, holds, releases, adoptions;
    int fail_after, fail_release, fail_adopt;
};
static struct model model;
static pthread_mutex_t model_lock = PTHREAD_MUTEX_INITIALIZER;
static unsigned logged_query, logged_hold, logged_complete, logged_reuse;
static void capture_early_log(const char *message)
{
    if (strstr(message, "task address query kr=0")) logged_query++;
    if (strstr(message, "phase=hold")) logged_hold++;
    if (strstr(message, "prepared=4/4")) logged_complete++;
    if (strstr(message, "reusing complete")) logged_reuse++;
}
/* Compile the actual Wine handoff body against real Mach APIs. Only Wine's
 * metadata helpers are modeled here; the pool and native mappings are real. */
typedef uint32_t NTSTATUS;
typedef uintptr_t UINT_PTR;
#define STATUS_CONFLICTING_ADDRESSES 0xc0000018u
#define STATUS_NO_MEMORY 0xc0000017u
#define STATUS_SUCCESS 0
#define host_page_mask (vm_page_size - 1)
#define ROUND_SIZE(offset, size, mask) (((offset) + (size) + (mask)) & ~(size_t)(mask))
struct file_view { void *base; size_t size; };
static struct file_view views[4];
static unsigned view_count, notes;
static int fail_view;
static pthread_mutex_t virtual_mutex = PTHREAD_MUTEX_INITIALIZER;
static void server_enter_uninterrupted_section(pthread_mutex_t *lock, sigset_t *signals)
{
    (void)signals;
    assert(!pthread_mutex_lock(lock));
}
static void server_leave_uninterrupted_section(pthread_mutex_t *lock, sigset_t *signals)
{
    (void)signals;
    assert(!pthread_mutex_unlock(lock));
}
static struct file_view *find_view_range(void *base, size_t size)
{
    for (unsigned i = 0; i < view_count; i++)
        if ((uintptr_t)base < (uintptr_t)views[i].base + views[i].size &&
            (uintptr_t)views[i].base < (uintptr_t)base + size) return &views[i];
    return NULL;
}
static NTSTATUS create_view(struct file_view **out, void *base, size_t size, unsigned int vprot)
{
    assert(!vprot); /* MEM_RESERVE/PAGE_NOACCESS, without a committed bit. */
    if (fail_view) { fail_view = 0; return STATUS_NO_MEMORY; }
    assert(view_count < 4);
    *out = &views[view_count++];
    **out = (struct file_view){ base, size };
    return 0;
}
static void ios_place_note_new(void *base, size_t size)
{
    assert(view_count && base == views[view_count - 1].base && size == views[view_count - 1].size);
    notes++;
}
#include "wine-adopt-under-test.h"
static uint64_t cage_base;
#define IOS_CAGE_BASE cage_base
#define IOS_CAGE_REAL_SIZE 0x1ffff0000ull
static int ios_cage_holdback_live, ios_cage_window_tail_live, ios_steam_cef_cage_held;
static int ios_steam_cef_session_active;
static int ios_steam_cef_no_rehold_cage;
/* The boot hold uses the actual anonymous mmap body. These hooks report or
 * guard the app's JIT ranges, which the isolated test does not create. */
static void ios_pool_va_warn(const char *operation, void *base, size_t size)
{ (void)base; (void)size; (void)operation; }
static void ios_jit_range_tripwire(const char *operation, void *base, size_t size, int prot, void *caller)
{ (void)operation; (void)base; (void)size; (void)prot; (void)caller; }
static struct { void *Peb; } cage_teb = { (void *)0x1234 };
#define NtCurrentTeb() (&cage_teb)
#include "wine-cage-under-test.h"

static void *prepare_cage_thread(void *unused)
{
    (void)unused;
    assert(!ios_steam_cef_prepare_cage());
    return NULL;
}

static void check_cage(void)
{
    const uint64_t full = 0x200000000ull;
    mach_vm_address_t address = 0;
    for (uint64_t candidate = 0x7c00000000ull; candidate >= 0x1000000000ull; candidate -= full)
    {
        address = candidate;
        if (!mach_vm_map(mach_task_self(), &address, IOS_CAGE_REAL_SIZE, 0, VM_FLAGS_FIXED,
            MEMORY_OBJECT_NULL, 0, 0, VM_PROT_NONE, VM_PROT_ALL, VM_INHERIT_COPY))
        { cage_base = candidate; break; }
    }
    /* ASan can reserve the entire low candidate band for shadow memory
     * on Apple Silicon. Still require an aligned, real 8 GiB Mach mapping
     * and the same fixed-address adoption, edge and rollback checks. */
    if (!cage_base) {
        address = 0;
        assert(!mach_vm_map(mach_task_self(), &address, full, full - 1, VM_FLAGS_ANYWHERE,
            MEMORY_OBJECT_NULL, 0, 0, VM_PROT_NONE, VM_PROT_ALL, VM_INHERIT_COPY));
        assert(!(address & (full - 1)));
        cage_base = address;
        assert(!mach_vm_deallocate(mach_task_self(), address + IOS_CAGE_REAL_SIZE, full - IOS_CAGE_REAL_SIZE));
    }
    assert(cage_base);
    const uint64_t base = cage_base;
    /* Free the probe, then use virtual_init's actual boot mmap path. */
    assert(!mach_vm_deallocate(mach_task_self(), base, IOS_CAGE_REAL_SIZE));
    ios_cage_holdback_init();
    assert(ios_cage_holdback_live);
    assert(ios_steam_cef_adopt_cage(NULL, base, full - 65536));
    assert(ios_steam_cef_adopt_cage(NULL, base + full, full));
    ios_cage_window_tail_live = 1;
    assert(ios_steam_cef_adopt_cage(NULL, base, full));
    ios_cage_window_tail_live = 0;
    /* A foreign mapping in the missing 64 KiB must survive refusal. */
    address = base + IOS_CAGE_REAL_SIZE;
    assert(!mach_vm_map(mach_task_self(), &address, 65536, 0, VM_FLAGS_FIXED,
        MEMORY_OBJECT_NULL, 0, 0, VM_PROT_READ | VM_PROT_WRITE, VM_PROT_ALL, VM_INHERIT_COPY));
    *(volatile unsigned char *)(uintptr_t)address = 0x5a;
    /* Reproduce log 74: a child has registered a view at the unheld edge. */
    views[view_count++] = (struct file_view){(void *)(uintptr_t)address, 4096};
    assert(ios_steam_cef_prepare_cage() == STATUS_CONFLICTING_ADDRESSES);
    assert(ios_steam_cef_adopt_cage(NULL, base, full));
    assert(*(volatile unsigned char *)(uintptr_t)address == 0x5a && ios_cage_holdback_live && view_count == 1);
    view_count = 0;
    assert(ios_steam_cef_prepare_cage() == STATUS_CONFLICTING_ADDRESSES);
    assert(*(volatile unsigned char *)(uintptr_t)address == 0x5a && !ios_steam_cef_cage_held);
    assert(!mach_vm_deallocate(mach_task_self(), address, 65536));
    /* The real before-spawn call closes the gap. Concurrent calls are safe,
     * and the same child allocation now fails without disturbing the hold. */
    pthread_t preparations[8];
    for (unsigned i = 0; i < 8; i++) assert(!pthread_create(&preparations[i], NULL, prepare_cage_thread, NULL));
    for (unsigned i = 0; i < 8; i++) assert(!pthread_join(preparations[i], NULL));
    assert(ios_steam_cef_cage_held && !ios_cage_holdback_live && !ios_steam_cef_pool_validate_hold(base, full));
    address = base + IOS_CAGE_REAL_SIZE;
    assert(mach_vm_map(mach_task_self(), &address, 4096, 0, VM_FLAGS_FIXED,
        MEMORY_OBJECT_NULL, 0, 0, VM_PROT_READ | VM_PROT_WRITE, VM_PROT_ALL, VM_INHERIT_COPY));
    /* Failed Wine metadata creation retains the complete native hold. */
    fail_view = 1;
    assert(ios_steam_cef_adopt_cage(NULL, base, full) == STATUS_NO_MEMORY);
    assert(ios_steam_cef_cage_held && !ios_cage_holdback_live && !view_count);
    assert(!ios_steam_cef_pool_validate_hold(base, IOS_CAGE_REAL_SIZE));
    assert(!ios_steam_cef_pool_validate_hold(base, full));
    /* A committed subrange makes the original hold ineligible. */
    assert(!mach_vm_protect(mach_task_self(), base + vm_page_size, vm_page_size, 0, VM_PROT_READ));
    assert(ios_steam_cef_adopt_cage(NULL, base, full));
    assert(!mach_vm_protect(mach_task_self(), base + vm_page_size, vm_page_size, 0, VM_PROT_NONE));
    assert(!ios_steam_cef_adopt_cage(NULL, base, full));
    assert(!ios_cage_holdback_live && view_count == 1 && views[0].base == (void *)(uintptr_t)base && views[0].size == full);
    assert(!ios_steam_cef_pool_validate_hold(base, full));
    assert(ios_steam_cef_adopt_cage(NULL, base, full));
    assert(!mach_vm_protect(mach_task_self(), base, vm_page_size, 0, VM_PROT_READ | VM_PROT_WRITE));
    assert(!mach_vm_protect(mach_task_self(), base + full - vm_page_size, vm_page_size, 0, VM_PROT_READ | VM_PROT_WRITE));
    *(volatile unsigned char *)(uintptr_t)base = 0xa5;
    *(volatile unsigned char *)(uintptr_t)(base + full - 1) = 0x5a;
    assert(*(volatile unsigned char *)(uintptr_t)base == 0xa5);
    assert(!mach_vm_deallocate(mach_task_self(), base, full));
    view_count = 0;
    assert(ios_steam_cef_pool_validate_hold(base, full));
    puts("PASS: production boot mmap and before-spawn completion prevent the log-74 edge allocation, concurrent preparation is idempotent, foreign views survive refusal, full hold survives metadata failure, handoff owns both boundary pages and releases the exact full range");
}
void madeira_steam_cef_address_failure(const char *run_id)
{
    (void)run_id;
    assert(!"early-pool test must not report a guest exit");
}
void madeira_steam_initial_window_failure(const char *run_id)
{
    (void)run_id;
    assert(!"early-pool test must not report a guest exit");
}

static unsigned int hold(void *context, uint64_t base, uint64_t size)
{
    struct model *m = context;
    m->calls++;
    assert(base + (size == pool ? 0 : guard) >= pool && size >= pool && size <= pool + guard);
    assert(base + size <= 0x8000000000ull);
    assert(!((base + (size == pool ? 0 : guard)) & (pool - 1)));
    if (m->fail_after >= 0 && m->holds >= (unsigned)m->fail_after) return 12;
    for (unsigned i = 0; i < m->count; i++)
        if (base < m->ranges[i].base + m->ranges[i].size && m->ranges[i].base < base + size) return 3;
    assert(m->count < 16);
    m->ranges[m->count++] = (struct range){ base, size, 1, 0 };
    m->holds++;
    return 0;
}
static unsigned int release(void *context, uint64_t base, uint64_t size)
{
    struct model *m = context;
    if (m->fail_release) return 5;
    for (unsigned i = 0; i < m->count; i++)
        if (m->ranges[i].base == base && m->ranges[i].size == size)
        {
            assert(m->ranges[i].owned && !m->ranges[i].adopted);
            m->ranges[i] = m->ranges[--m->count];
            m->releases++;
            return 0;
        }
    assert(!"release must own the exact mapping");
    return 1;
}
static unsigned int adopt(void *context, uint64_t base, uint64_t size)
{
    struct model *m = context;
    unsigned int result = 0xc0000018u;
    pthread_mutex_lock(&model_lock);
    if (m->fail_adopt) { m->fail_adopt--; result = 0xc0000017u; }
    else
        for (unsigned i = 0; i < m->count; i++)
            if (m->ranges[i].base == base && m->ranges[i].size == size)
            {
                assert(m->ranges[i].owned && !m->ranges[i].adopted);
                m->ranges[i].adopted = 1;
                m->adoptions++;
                result = 0;
                break;
            }
    pthread_mutex_unlock(&model_lock);
    return result;
}
static int take(uint64_t size, uint64_t *placed)
{
    return ios_steam_cef_pool_take_early(run, 1, helper, chars, 0x8664,
        size == pool ? 0x135400000000ull : 0x1933ffff0000ull, size, 0x2000, 1,
        0x8000000000ull, adopt, &model, placed);
}
static void *prepare_thread(void *unused)
{
    (void)unused;
    assert(ios_steam_cef_pool_prepare(0x8000000000ull, hold, release, &model) == 4);
    return NULL;
}
static void *take_thread(void *kind)
{
    uint64_t placed;
    take(kind ? pool + guard : pool, &placed);
    return NULL;
}
static void qualify(const char *path)
{
    FILE *file = fopen(path, "rb");
    unsigned char *image = malloc(0x166000);
    assert(file && image && fread(image, 1, 0x166000, file) == 0x166000);
    fclose(file);
    const char *name = "C:\\Program Files\\Steam Client\\bin\\cef\\cef.win64\\steamwebhelper.exe";
    chars = strlen(name);
    for (size_t i = 0; i < chars; i++) helper[i] = (unsigned char)name[i];
    ios_steam_cef_pool_image(run, 1, helper, chars, 0x8664, image, 0x166000);
    free(image);
}
static unsigned int adopt_native(void *context, uint64_t base, uint64_t size)
{
    struct range *ranges = context;
    static unsigned count;
    assert(!ios_steam_cef_pool_validate_hold(base, size));
    fail_view = 1;
    assert(ios_steam_cef_adopt_early(NULL, base, size) == STATUS_NO_MEMORY);
    assert(!ios_steam_cef_adopt_early(NULL, base, size));
    assert(ios_steam_cef_adopt_early(NULL, base, size) == STATUS_CONFLICTING_ADDRESSES);
    ranges[count++] = (struct range){ base, size, 1, 1 };
    return 0;
}
int main(int argc, char **argv)
{
    assert(argc == 3);
    if (!strcmp(argv[2], "cage")) { check_cage(); return 0; }
    model.fail_after = -1;
    qualify(argv[1]);
    if (!strcmp(argv[2], "native"))
    {
        struct range ranges[4] = {0};
        assert(madeira_steam_cef_prepare_pools_logged(capture_early_log) == 4);
        assert(logged_query == 1 && logged_hold >= 4 && logged_complete == 1);
        assert(madeira_steam_cef_prepare_pools_logged(capture_early_log) == 4);
        assert(logged_query == 2 && logged_reuse == 1);
        for (unsigned i = 0; i < 4; i++)
        {
            uint64_t placed, size = pool + ((i & 1) ? guard : 0);
            /* macOS can have a larger map than iPad, so use the actual limit. */
            task_vm_info_data_t info;
            mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
            assert(task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &n) == KERN_SUCCESS);
            uint64_t hint = ((info.max_address + pool - 1) & ~(pool - 1)) + pool;
            if (size != pool) hint -= guard;
            assert(ios_steam_cef_pool_take_early(run, 1, helper, chars, 0x8664,
                hint, size, 0x2000, 1,
                info.max_address, adopt_native, ranges, &placed));
        }
        assert(view_count == 4 && notes == 4);
        uint64_t middle = ranges[0].base + pool / 2;
        assert(mach_vm_protect(mach_task_self(), middle, vm_page_size, 0, VM_PROT_READ) == KERN_SUCCESS);
        assert(ios_steam_cef_pool_validate_hold(ranges[0].base, ranges[0].size) == KERN_PROTECTION_FAILURE);
        assert(mach_vm_protect(mach_task_self(), middle, vm_page_size, 0, VM_PROT_NONE) == KERN_SUCCESS);
        assert(mach_vm_deallocate(mach_task_self(), middle, vm_page_size) == KERN_SUCCESS);
        assert(ios_steam_cef_pool_validate_hold(ranges[0].base, ranges[0].size) == KERN_INVALID_ADDRESS);
        mach_vm_address_t repair = middle;
        assert(mach_vm_map(mach_task_self(), &repair, vm_page_size, 0, VM_FLAGS_FIXED,
            MEMORY_OBJECT_NULL, 0, 0, VM_PROT_NONE, VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE) == KERN_SUCCESS);
        assert(!ios_steam_cef_pool_validate_hold(ranges[0].base, ranges[0].size));
        for (unsigned i = 0; i < 4; i++)
        {
            uint64_t first = ranges[i].base + (ranges[i].size == pool ? 0 : guard);
            uint64_t last = ranges[i].base + ranges[i].size - vm_page_size;
            assert(mach_vm_protect(mach_task_self(), first, vm_page_size, 0, VM_PROT_READ | VM_PROT_WRITE) == KERN_SUCCESS);
            assert(mach_vm_protect(mach_task_self(), last, vm_page_size, 0, VM_PROT_READ | VM_PROT_WRITE) == KERN_SUCCESS);
            *(volatile uint64_t *)(uintptr_t)first = 123 + i;
            *(volatile uint64_t *)(uintptr_t)last = 456 + i;
            assert(*(volatile uint64_t *)(uintptr_t)first == 123 + i);
            assert(*(volatile uint64_t *)(uintptr_t)last == 456 + i);
        }
        for (unsigned i = 0; i < 4; i++)
            assert(mach_vm_deallocate(mach_task_self(), ranges[i].base, ranges[i].size) == KERN_SUCCESS);
        puts("PASS: actual Mach kernel simultaneously held 64 GiB plus two guards; split regions validated, middle protection/gap errors rejected, mappings stayed owned through handoff and boundary pages are independent");
        return 0;
    }
    /* Known occupied upper band forces the search into other aligned slots. */
    model.ranges[model.count++] = (struct range){ 0x7000000000ull, 0x1000000000ull, 0, 0 };
    if (!strcmp(argv[2], "rollback"))
    {
        model.fail_after = 2;
        model.fail_release = 1;
        assert(!ios_steam_cef_pool_prepare(0x8000000000ull, hold, release, &model));
        assert(!madeira_steam_cef_prepared_pool_count() && model.count == 3);
        unsigned calls = model.calls;
        assert(!ios_steam_cef_pool_prepare(0x8000000000ull, hold, release, &model) && model.calls == calls);
        model.fail_release = 0;
        model.fail_after = -1;
        assert(ios_steam_cef_pool_prepare(0x8000000000ull, hold, release, &model) == 4);
        assert(model.count == 5 && model.releases == 2);
        puts("PASS: partial preparation rollback, failed cleanup ownership, retry and foreign mapping preservation");
        return 0;
    }
    if (!strcmp(argv[2], "small"))
    {
        assert(!ios_steam_cef_pool_prepare(0xfc0000000ull, hold, release, &model));
        assert(model.count == 1 && !madeira_steam_cef_prepared_pool_count());
        puts("PASS: smaller task cannot fit four full pools; partial holds were released");
        return 0;
    }
    pthread_t threads[16];
    for (unsigned i = 0; i < 16; i++) assert(!pthread_create(&threads[i], NULL, prepare_thread, NULL));
    for (unsigned i = 0; i < 16; i++) assert(!pthread_join(threads[i], NULL));
    assert(model.holds == 4 && model.count == 5 && madeira_steam_cef_prepared_pool_count() == 4);
    unsigned calls = model.calls;
    uint64_t placed = 0xbeef;
    assert(!ios_steam_cef_pool_take_early(run, 2, helper, chars, 0x8664,
        0x135400000000ull, pool, 0x2000, 1, 0x8000000000ull, adopt, &model, &placed));
    assert(!ios_steam_cef_pool_take_early(run, 1, helper, chars, 0x14c,
        0x135400000000ull, pool, 0x2000, 1, 0x8000000000ull, adopt, &model, &placed));
    assert(!ios_steam_cef_pool_take_early(run, 1, helper, chars, 0x8664,
        0x4000000000ull, pool, 0x2000, 1, 0x8000000000ull, adopt, &model, &placed));
    assert(placed == 0xbeef && !model.adoptions);
    model.fail_adopt = 1;
    assert(!take(pool, &placed) && placed == 0xbeef);
    for (unsigned i = 0; i < 16; i++)
        assert(!pthread_create(&threads[i], NULL, take_thread, (void *)(uintptr_t)(i & 1)));
    for (unsigned i = 0; i < 16; i++) assert(!pthread_join(threads[i], NULL));
    assert(model.adoptions == 4 && model.calls == calls && !model.releases);
    assert(!take(pool, &placed) && !take(pool + guard, &placed));
    assert(ios_steam_cef_pool_prepare(0x8000000000ull, hold, release, &model) == 4);
    assert(model.holds == 4 && !model.releases);
    puts("PASS: four dynamic slots, concurrent repeated preparation, identity gates, failed adoption retry and exactly-once concurrent handoff without any unmap");
    return 0;
}
