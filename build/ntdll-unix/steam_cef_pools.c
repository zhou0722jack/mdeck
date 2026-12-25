/* SPDX-License-Identifier: GPL-3.0-or-later */
#include "steam_cef_pools.h"
#include "steam_cef_guard.h"
#include <pthread.h>
#include <stdio.h>
#include <stdarg.h>
#include <string.h>
#include <mach/mach.h>

/* mach_vm.h is unavailable in the iPhoneOS SDK. These libsystem interfaces
 * operate on the task's actual 64-bit map, including addresses above 64 GiB. */
extern kern_return_t mach_vm_map(vm_map_t, mach_vm_address_t *, mach_vm_size_t, mach_vm_offset_t,
                                 int, mem_entry_name_port_t, memory_object_offset_t, boolean_t,
                                 vm_prot_t, vm_prot_t, vm_inherit_t);
extern kern_return_t mach_vm_deallocate(vm_map_t, mach_vm_address_t, mach_vm_size_t);
extern kern_return_t mach_vm_region(vm_map_t, mach_vm_address_t *, mach_vm_size_t *,
                                    vm_region_flavor_t, vm_region_info_t,
                                    mach_msg_type_number_t *, mach_port_t *);

#define CEF_POOL_SIZE (16ull << 30)
#define CEF_POOL_GUARD 0x10000ull
#define CEF_POOL_COUNT 4

/* Valve bins_cef_win64.zip.0bad5abe29375d80e5bb0eedf714329369140164:
 * chrome_elf.dll 126.0.6478.183, SHA256
 * 6358830f96f36efa7516b3277cf69c1f132f97d4d93c365ccf061a7cf11e1e39.
 * Match relocated-image-invariant code plus PE identity. No binary patching. */
static const unsigned char pa126_allocate_code[64] = {
    0x10,0x00,0x00,0x74,0x23,0x48,0x8d,0x0d,0x7a,0x17,0x10,0x00,0xe8,0x85,0xc3,0x02,
    0x00,0x89,0xc6,0x48,0x8d,0x0d,0x5c,0x17,0x10,0x00,0xff,0x15,0x66,0x6e,0x0c,0x00,
    0x89,0xf0,0x48,0x83,0xc4,0x20,0x5e,0xc3,0x48,0x8d,0x0d,0x57,0x17,0x10,0x00,0xe8,
    0x22,0xf9,0xff,0xff,0xc6,0x05,0x43,0x17,0x10,0x00,0x01,0xeb,0xc8,0x48,0x8d,0x0d
};
static const unsigned char pa126_failure_code[32] = {
    0x48,0x8d,0x4c,0x24,0x24,0xc7,0x01,0x2f,0x00,0x00,0x00,0xe8,0xdc,0xc4,0xf3,0xff,
    0xcc,0xcc,0x0f,0x0b,0xcc,0xcc,0xcc,0xcc,0xcc,0xcc,0xcc,0xcc,0x48,0x83,0xec,0x28
};
static uint32_t read32(const unsigned char *p)
{
    return (uint32_t)p[0] | (uint32_t)p[1]<<8 | (uint32_t)p[2]<<16 | (uint32_t)p[3]<<24;
}
/* The paired 4 GiB experiment keeps this allocator entry point intact. Match
 * its own code and changed pool mask, separately from the older Valve build. */
static int pa126_small_image(const unsigned char *mapped, size_t size)
{
    (void)size;
    static const unsigned char allocate[32] = {
        0x41,0x57,0x41,0x56,0x41,0x55,0x41,0x54,0x56,0x57,0x55,0x53,0x48,0x83,0xec,0x38,
        0x4c,0x89,0xce,0x4c,0x89,0xc7,0x48,0x89,0xd3,0x49,0x89,0xcf,0x44,0x8b,0xb4,0x24
    };
    static const unsigned char mask[17] = {
        0x48,0x89,0xd0,0x48,0xb9,0,0,0,0,0xff,0xff,0xff,0xff,0x48,0x21,0xd1,0x48
    };
    return !memcmp(mapped + 0x47bf0, allocate, sizeof(allocate)) &&
           !memcmp(mapped + 0xe3780, mask, sizeof(mask));
}
int ios_steam_cef_pa126_image(const unsigned char *mapped, size_t size)
{
    uint32_t pe;
    if (!mapped || size < 0x166000 || size > 0x168000 || mapped[0]!='M' || mapped[1]!='Z') return 0;
    pe = read32(mapped+0x3c);
    if (pe < 64 || pe > size-84 || memcmp(mapped+pe,"PE\0\0",4) ||
        mapped[pe+4]!=0x64 || mapped[pe+5]!=0x86 || read32(mapped+pe+8)!=0x66956fee ||
        read32(mapped+pe+80)!=0x166000) return 0;
    return (!memcmp(mapped+0x4e0aa,pa126_allocate_code,sizeof(pa126_allocate_code)) &&
            !memcmp(mapped+0xdc0f4,pa126_failure_code,sizeof(pa126_failure_code))) ||
           pa126_small_image(mapped, size);
}

static pthread_mutex_t pool_lock=PTHREAD_MUTEX_INITIALIZER;
static struct { uintptr_t owner;char run[37]; uint64_t pool_size; } qualified[32];
static struct {
    uint64_t base, size;
    enum { POOL_EMPTY, POOL_HELD, POOL_ADOPTING, POOL_ADOPTED } state;
} early_pools[CEF_POOL_COUNT];
static int early_ready;
static ios_steam_cef_release_pool early_release;
static void *early_context;
static _Thread_local void (*early_log_callback)(const char *message);

static void early_log(const char *format, ...)
{
    char message[1024];
    va_list args;
    va_start(args, format);
    vsnprintf(message, sizeof(message), format, args);
    va_end(args);
    if (early_log_callback) early_log_callback(message);
    else fputs(message, stderr);
}

/* Try every aligned position within the real task limit. Kernel reservation,
 * rather than the size of a Wine bookkeeping gap, decides availability. */
static unsigned int reserve_aligned_pool(uint64_t host_limit, uint64_t size,
                                         ios_steam_cef_fixed_reserve reserve, void *context,
                                         unsigned int slot, const char *phase, uint64_t *placed)
{
    uint64_t unit = size == (8ull << 30) ? size :
                    (size == (4ull << 30) || size == (4ull << 30) + CEF_POOL_GUARD) ?
                    (4ull << 30) : CEF_POOL_SIZE;
    uint64_t guard = size - unit;
    uint64_t aligned, candidate;
    unsigned int status = 0xc0000017u;
    if (host_limit < size + unit) return status;
    if (unit == (4ull << 30) && guard == CEF_POOL_GUARD)
    {
        static const uint64_t paired_aligned[2] = { 0x7500000000ull, 0x7700000000ull };
        unsigned int pi;
        for (pi = 0; pi < 2; pi++)
        {
            aligned = paired_aligned[pi];
            if (aligned < unit || aligned > host_limit - unit) continue;
            candidate = aligned - guard;
            status = reserve(context, candidate, size);
            early_log("[steam-cef-early] phase=%s slot=%u kind=guarded-paired base=0x%llx size=0x%llx "
                      "limit=0x%llx status=0x%x\n", phase, slot, (unsigned long long)candidate,
                      (unsigned long long)size, (unsigned long long)host_limit, status);
            if (!status) { *placed = candidate; return 0; }
        }
    }
    aligned = (host_limit - unit) & ~(unit - 1);
    for (; aligned >= unit; aligned -= unit)
    {
        candidate = aligned - guard;
        status = reserve(context, candidate, size);
        early_log("[steam-cef-early] phase=%s slot=%u kind=%s base=0x%llx size=0x%llx "
                "limit=0x%llx status=0x%x\n", phase, slot, guard ? "guarded" : "regular",
                (unsigned long long)candidate, (unsigned long long)size,
                (unsigned long long)host_limit, status);
        if (!status) { *placed = candidate; return 0; }
    }
    return status;
}

int ios_steam_cef_pool_prepare(uint64_t host_limit, ios_steam_cef_fixed_reserve hold,
                              ios_steam_cef_release_pool release, void *context)
{
    unsigned int i, status = 0;
    int remaining = 0;
    if (!hold || !release) return 0;
    pthread_mutex_lock(&pool_lock);
    if (early_ready)
    {
        early_log("[steam-cef-early] reusing complete four-pool reservation\n");
        pthread_mutex_unlock(&pool_lock);
        return CEF_POOL_COUNT;
    }
    /* A previous failed deallocation still belongs to us. Retry its release
     * before making another set, without forgetting any retained mapping. */
    for (i = 0; i < CEF_POOL_COUNT; i++)
        if (early_pools[i].state == POOL_HELD)
        {
            status = early_release(early_context, early_pools[i].base, early_pools[i].size);
            if (!status) early_pools[i].state = POOL_EMPTY;
            else remaining++;
        }
    if (remaining) { pthread_mutex_unlock(&pool_lock); return 0; }
    early_release = release;
    early_context = context;
    for (i = 0; i < CEF_POOL_COUNT; i++)
    {
        uint64_t size = CEF_POOL_SIZE + ((i & 1) ? CEF_POOL_GUARD : 0);
        uint64_t base;
        status = reserve_aligned_pool(host_limit, size, hold, context, i, "hold", &base);
        if (status) break;
        early_pools[i].base = base;
        early_pools[i].size = size;
        early_pools[i].state = POOL_HELD;
    }
    if (!status) early_ready = 1;
    else
        for (i = 0; i < CEF_POOL_COUNT; i++)
            if (early_pools[i].state == POOL_HELD)
            {
                unsigned int result = release(context, early_pools[i].base, early_pools[i].size);
                early_log("[steam-cef-early] phase=rollback slot=%u status=0x%x\n", i, result);
                if (!result) early_pools[i].state = POOL_EMPTY;
            }
    early_log("[steam-cef-early] prepared=%u/4 status=0x%x; two regular and two guarded pools\n",
            early_ready ? CEF_POOL_COUNT : 0, status);
    remaining = early_ready ? CEF_POOL_COUNT : 0;
    pthread_mutex_unlock(&pool_lock);
    return remaining;
}

int madeira_steam_cef_prepared_pool_count(void)
{
    int count;
    pthread_mutex_lock(&pool_lock);
    count = early_ready ? CEF_POOL_COUNT : 0;
    pthread_mutex_unlock(&pool_lock);
    return count;
}

void ios_steam_cef_pool_release_early(void)
{
    unsigned int i, released = 0;
    pthread_mutex_lock(&pool_lock);
    if (early_release)
    {
        for (i = 0; i < CEF_POOL_COUNT; i++)
        {
            if (early_pools[i].state == POOL_HELD)
            {
                unsigned int st = early_release(early_context, early_pools[i].base, early_pools[i].size);
                if (!st)
                {
                    early_pools[i].state = POOL_EMPTY;
                    released++;
                }
            }
        }
    }
    if (released)
    {
        early_ready = 0;
        early_log("[steam-cef-early] released %u unadopted early pool(s) for game launch\n", released);
    }
    pthread_mutex_unlock(&pool_lock);
}

unsigned int ios_steam_cef_pool_validate_hold(uint64_t base, uint64_t size)
{
    uint64_t cursor = base, end;
    unsigned int regions = 0;
    if (!size || size > UINT64_MAX - base) return KERN_INVALID_ARGUMENT;
    end = base + size;
    /* A single large mach_vm_map can appear as many region records. Every
     * byte must remain mapped with the expected protections, across splits. */
    while (cursor < end)
    {
        mach_vm_address_t address = cursor;
        mach_vm_size_t span = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        kern_return_t kr = mach_vm_region(mach_task_self(), &address, &span, VM_REGION_BASIC_INFO_64,
                                          (vm_region_info_t)&info, &count, &object);
        if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
        if (kr != KERN_SUCCESS) return (unsigned int)kr;
        if (address > cursor || !span || span > UINT64_MAX - address || address + span <= cursor)
            return KERN_INVALID_ADDRESS;
        if (info.protection != VM_PROT_NONE ||
            (info.max_protection & (VM_PROT_READ | VM_PROT_WRITE)) != (VM_PROT_READ | VM_PROT_WRITE))
            return KERN_PROTECTION_FAILURE;
        cursor = address + span;
        regions++;
    }
    early_log("[steam-cef-early] native range verified base=0x%llx size=0x%llx "
            "regions=%u prot=none max=rw\n", (unsigned long long)base, (unsigned long long)size, regions);
    return 0;
}

static unsigned int hold_native_pool(void *context, uint64_t base, uint64_t size)
{
    mach_vm_address_t address = base;
    kern_return_t kr;
    unsigned int validation;
    (void)context;
    kr = mach_vm_map(mach_task_self(), &address, size, 0, VM_FLAGS_FIXED,
                     MEMORY_OBJECT_NULL, 0, 0, VM_PROT_NONE, VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE);
    if (kr != KERN_SUCCESS)
    {
        mach_vm_address_t next = base;
        mach_vm_size_t span = 0;
        vm_region_basic_info_data_64_t info = {0};
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        kern_return_t query = mach_vm_region(mach_task_self(), &next, &span, VM_REGION_BASIC_INFO_64,
                                             (vm_region_info_t)&info, &count, &object);
        if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
        early_log("[steam-cef-early] native hold rejected base=0x%llx size=0x%llx kr=%d "
                  "region_kr=%d next=0x%llx span=0x%llx prot=%d/%d shared=%d\n",
                  (unsigned long long)base, (unsigned long long)size, kr, query,
                  (unsigned long long)next, (unsigned long long)span,
                  info.protection, info.max_protection, info.shared);
        return (unsigned int)kr;
    }
    validation = ios_steam_cef_pool_validate_hold(base, size);
    if (!validation) return 0;
    /* The successful fixed map is ours even when the follow-up query fails.
     * Keep it recorded so preparation's rollback can release it reliably. */
    early_log("[steam-cef-early] native protection query unavailable kr=%d; "
            "fixed PROT_NONE mapping remains owned and will be checked again at handoff\n", validation);
    return 0;
}

static unsigned int release_native_pool(void *context, uint64_t base, uint64_t size)
{
    (void)context;
    return (unsigned int)mach_vm_deallocate(mach_task_self(), base, size);
}

int madeira_steam_cef_prepare_pools(void)
{
    task_vm_info_data_t info = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    kern_return_t kr = task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &count);
    early_log("[steam-cef-early] task address query kr=%d count=%u required=%u "
              "min=0x%llx max=0x%llx\n", kr, count, TASK_VM_INFO_REV2_COUNT,
              (unsigned long long)info.min_address, (unsigned long long)info.max_address);
    if (kr != KERN_SUCCESS || count < TASK_VM_INFO_REV2_COUNT || !info.max_address)
    {
        early_log("[steam-cef-early] cannot read task address limit kr=%d\n", kr);
        return 0;
    }
    return ios_steam_cef_pool_prepare(info.max_address, hold_native_pool, release_native_pool, NULL);
}

int madeira_steam_cef_prepare_pools_logged(void (*log)(const char *message))
{
    void (*previous)(const char *) = early_log_callback;
    early_log_callback = log;
    int result = madeira_steam_cef_prepare_pools();
    early_log_callback = previous;
    return result;
}

void ios_steam_cef_pool_image(const char *run, uintptr_t owner, const uint16_t *image, size_t chars,
                              unsigned int machine, const unsigned char *mapped, size_t size)
{
    size_t i,slot=32;
    if (!owner || !ios_steam_cef_valid_run(run) || !ios_steam_cef_win64_helper(image,chars,machine)) return;
    if (!ios_steam_cef_pa126_image(mapped,size))
    {
        ios_steam_cef_pool_forget(run,owner);
        fprintf(stderr,"[steam-cef-va] chrome_elf build not recognized; version-specific aligned placement remains disabled\n");
        return;
    }
    pthread_mutex_lock(&pool_lock);
    for (i=0;i<32;i++)
    {
        if (qualified[i].owner==owner && !strcmp(qualified[i].run,run)) {slot=i;break;}
        if (!qualified[i].owner && slot==32) slot=i;
    }
    if (slot<32)
    {
        qualified[slot].owner=owner;
        qualified[slot].pool_size=pa126_small_image(mapped,size) ? (4ull << 30) : CEF_POOL_SIZE;
        memcpy(qualified[slot].run,run,37);
    }
    pthread_mutex_unlock(&pool_lock);
    if (slot<32) fprintf(stderr,"[steam-cef-va] verified Chromium 126 allocator; full-size aligned pool placement enabled for this helper\n");
}
void ios_steam_cef_pool_forget(const char *run, uintptr_t owner)
{
    size_t i;
    if (!owner || !ios_steam_cef_valid_run(run)) return;
    pthread_mutex_lock(&pool_lock);
    for (i=0;i<32;i++)
        if (qualified[i].owner==owner && !strcmp(qualified[i].run,run)) qualified[i].owner=0;
    pthread_mutex_unlock(&pool_lock);
}

static int pool_request_known(const char *run, uintptr_t owner, const uint16_t *image, size_t chars,
                               unsigned int machine, uint64_t hint, uint64_t size, unsigned int type,
                               unsigned int protect, uint64_t host_limit)
{
    int known = 0;
    size_t i;
    if (!owner || !ios_steam_cef_valid_run(run) || !ios_steam_cef_win64_helper(image, chars, machine) ||
        type != 0x2000 || protect != 1 || !host_limit || hint < host_limit) return 0;
    pthread_mutex_lock(&pool_lock);
    for (i = 0; i < 32; i++)
        if (qualified[i].owner == owner && !strcmp(qualified[i].run, run))
        {
            uint64_t unit = qualified[i].pool_size;
            known = (size == unit && !(hint & (unit - 1))) ||
                    (size == unit + CEF_POOL_GUARD && (hint & (unit - 1)) == unit - CEF_POOL_GUARD) ||
                    (unit == (4ull << 30) && size == (8ull << 30) && !(hint & (size - 1)));
            break;
        }
    pthread_mutex_unlock(&pool_lock);
    return known;
}

int ios_steam_cef_cage_request(const char *run, uintptr_t owner, const uint16_t *image, size_t chars,
                              unsigned int machine, uint64_t hint, uint64_t size, unsigned int type,
                              unsigned int protect, uint64_t host_limit)
{
    return size == (8ull << 30) && pool_request_known(run, owner, image, chars, machine,
                                                    hint, size, type, protect, host_limit);
}

int ios_steam_cef_pool_take_early(const char *run, uintptr_t owner, const uint16_t *image, size_t chars,
                                 unsigned int machine, uint64_t hint, uint64_t size, unsigned int type,
                                 unsigned int protect, uint64_t host_limit, ios_steam_cef_fixed_reserve adopt,
                                 void *context, uint64_t *placed)
{
    unsigned int i, slot = CEF_POOL_COUNT, status;
    uint64_t base = 0;
    if (!adopt || !placed || !pool_request_known(run, owner, image, chars, machine, hint, size,
                                                type, protect, host_limit)) return 0;
    pthread_mutex_lock(&pool_lock);
    if (early_ready)
        for (i = 0; i < CEF_POOL_COUNT; i++)
            if (early_pools[i].state == POOL_HELD && early_pools[i].size == size &&
                early_pools[i].base < host_limit && size <= host_limit - early_pools[i].base)
            {
                slot = i;
                base = early_pools[i].base;
                early_pools[i].state = POOL_ADOPTING;
                break;
            }
    pthread_mutex_unlock(&pool_lock);
    if (slot == CEF_POOL_COUNT) return 0;
    /* Never call Wine while holding pool_lock. Image registration takes that
     * lock while holding virtual_mutex, so the reverse order would deadlock. */
    status = adopt(context, base, size);
    pthread_mutex_lock(&pool_lock);
    early_pools[slot].state = status ? POOL_HELD : POOL_ADOPTED;
    pthread_mutex_unlock(&pool_lock);
    fprintf(stderr, "[steam-cef-early] phase=handoff slot=%u owner=0x%llx base=0x%llx "
            "size=0x%llx status=0x%x\n", slot, (unsigned long long)owner,
            (unsigned long long)base, (unsigned long long)size, status);
    if (status) return 0;
    *placed = base;
    return 1;
}

int ios_steam_cef_pool_reserve(const char *run, uintptr_t owner, const uint16_t *image, size_t chars,
                              unsigned int machine, uint64_t hint, uint64_t size, unsigned int type,
                              unsigned int protect, uint64_t host_limit, ios_steam_cef_fixed_reserve reserve,
                              void *context, uint64_t *placed)
{
    uint64_t candidate;
    unsigned int status;
    if (!placed || !reserve || !pool_request_known(run, owner, image, chars, machine, hint, size,
                                                 type, protect, host_limit)) return 0;
    /* PA126's out-of-map random hints enter an aligned search. Each successful
     * kernel reservation excludes that range from the following pool's search. */
    status=reserve_aligned_pool(host_limit, size, reserve, context, 0, "fallback", &candidate);
    if (status)
    {
        fprintf(stderr,"[steam-cef-va] full-size pool candidate unavailable (status=0x%x); ordinary allocation failure path preserved\n",status);
        return 0;
    }
    *placed=candidate;
    fprintf(stderr,"[steam-cef-va] real %llu MB %s pool reserved at 0x%llx; oversized alignment probe avoided\n",
        (unsigned long long)(size>>20),(size & (CEF_POOL_GUARD - 1)) || (size & CEF_POOL_GUARD) ?
        "guarded" : "aligned",(unsigned long long)candidate);
    return 1;
}
