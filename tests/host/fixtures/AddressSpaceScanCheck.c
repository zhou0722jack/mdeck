// Run the production scanner against real Mach holes and injected kernel errors.
#include <assert.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include <stdio.h>
#include <string.h>

static kern_return_t scan_task_info(task_name_t, task_flavor_t, task_info_t, mach_msg_type_number_t *);
#define task_info scan_task_info
#define mach_vm_region scan_region
#define mach_vm_map scan_map
#define mach_vm_deallocate scan_deallocate
#include "../../../app/Madeira/AddressSpaceScan.c"
#undef task_info
#undef mach_vm_region
#undef mach_vm_map
#undef mach_vm_deallocate

static const uint64_t gib = UINT64_C(1) << 30;
static uint64_t test_base, test_end, markers[2];
static int fake, query_error, query_short, region_error, reject_probe, fail_release;
static unsigned mapped, released, live;
static bool check_busy;
static bool inject_race;
static uint64_t raced_page;

static kern_return_t scan_task_info(task_name_t task, task_flavor_t flavor,
                                    task_info_t data, mach_msg_type_number_t *count)
{
    (void)task;
    assert(flavor == TASK_VM_INFO);
    if (query_error) return KERN_INVALID_ARGUMENT;
    task_vm_info_t info = (task_vm_info_t)data;
    info->min_address = test_base;
    info->max_address = test_end;
    *count = query_short ? TASK_VM_INFO_REV2_COUNT - 1 : TASK_VM_INFO_COUNT;
    return KERN_SUCCESS;
}

kern_return_t scan_region(vm_map_t task, mach_vm_address_t *address, mach_vm_size_t *size,
                          vm_region_flavor_t flavor, vm_region_info_t info,
                          mach_msg_type_number_t *count, mach_port_t *object)
{
    if (check_busy) {
        check_busy = false;
        MadeiraAddressScan concurrent;
        madeira_address_scan(&concurrent);
        assert(concurrent.busy && !concurrent.range_count && !concurrent.probe_count);
        madeira_address_scan_free(&concurrent);
    }
    if (region_error) return KERN_PROTECTION_FAILURE;
    if (!fake) {
        return mach_vm_region(task, address, size, flavor, info, count, object);
    }
    for (unsigned i = 0; i < 2; i++) {
        if (*address < markers[i] + vm_page_size) {
            *address = markers[i];
            *size = vm_page_size;
            *object = MACH_PORT_NULL;
            return KERN_SUCCESS;
        }
    }
    return KERN_INVALID_ADDRESS;
}

kern_return_t scan_map(vm_map_t task, mach_vm_address_t *address, mach_vm_size_t size,
                       mach_vm_offset_t mask, int flags, mem_entry_name_port_t object,
                       memory_object_offset_t offset, boolean_t copy,
                       vm_prot_t current, vm_prot_t maximum, vm_inherit_t inherit)
{
    assert(flags == VM_FLAGS_FIXED && !(flags & VM_FLAGS_OVERWRITE));
    assert(current == VM_PROT_NONE && maximum == (VM_PROT_READ | VM_PROT_WRITE));
    assert(!live && (*address % size) == 0);
    assert(*address >= test_base && size <= test_end - *address);
    for (unsigned i = 0; i < 2; i++)
        assert(*address + size <= markers[i] || *address >= markers[i] + vm_page_size);
    if (inject_race) {
        inject_race = false;
        mach_vm_address_t page = test_base + 16 * gib;
        assert(mach_vm_map(task, &page, vm_page_size, 0, VM_FLAGS_FIXED,
                           MACH_PORT_NULL, 0, FALSE, VM_PROT_READ | VM_PROT_WRITE,
                           VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE) == KERN_SUCCESS);
        raced_page = page;
        *(volatile uint64_t *)(uintptr_t)page = 0xfeedface;
    }
    if (reject_probe && *address == test_base + 16 * gib) return KERN_NO_SPACE;
    kern_return_t kr = fake ? KERN_SUCCESS : mach_vm_map(task, address, size, mask, flags,
                                                       object, offset, copy, current, maximum, inherit);
    if (kr == KERN_SUCCESS) { mapped++; live++; }
    return kr;
}

kern_return_t scan_deallocate(vm_map_t task, mach_vm_address_t address, mach_vm_size_t size)
{
    assert(live == 1);
    if (fail_release) return KERN_FAILURE;
    kern_return_t kr = fake ? KERN_SUCCESS : mach_vm_deallocate(task, address, size);
    if (kr == KERN_SUCCESS) { released++; live--; }
    return kr;
}

static void check_result(const MadeiraAddressScan *result, bool rejected)
{
    assert(!result->query_status && !result->probe_status && !result->release_status);
    assert(result->range_count == 3 && result->probe_count == 22);
    assert(result->ranges[0].base == test_base && result->ranges[0].size == 4 * gib);
    assert(result->ranges[1].base == markers[0] + vm_page_size);
    assert(result->ranges[2].base == markers[1] + vm_page_size);
    unsigned counts[3] = {0}, failures = 0;
    for (size_t i = 0; i < result->probe_count; i++) {
        const MadeiraAddressProbe *probe = &result->probes[i];
        if (probe->status != KERN_SUCCESS) {
            assert(rejected && probe->status == KERN_NO_SPACE);
            failures++;
        }
        if (probe->size == 4 * gib) counts[0]++;
        else if (probe->size == 8 * gib) counts[1]++;
        else { assert(probe->size == 16 * gib); counts[2]++; }
        // A later query must still find each successful probe unmapped.
        if (!fake && probe->status == KERN_SUCCESS) {
            mach_vm_address_t address = probe->base;
            mach_vm_size_t size;
            vm_region_basic_info_data_64_t info;
            mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
            mach_port_t object = MACH_PORT_NULL;
            kern_return_t kr = mach_vm_region(mach_task_self(), &address, &size,
                                             VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
                                             &count, &object);
            if (object) mach_port_deallocate(mach_task_self(), object);
            assert(kr == KERN_INVALID_ADDRESS || (kr == KERN_SUCCESS && address >= probe->base + probe->size));
        }
    }
    assert(counts[0] == 14 && counts[1] == 6 && counts[2] == 2);
    assert(failures == (rejected ? 3u : 0u));
    assert(mapped == released && !live);
}

int main(void)
{
    fake = 1;
    test_base = 16 * gib;
    test_end = test_base + 64 * gib;
    markers[0] = test_base + 4 * gib;
    markers[1] = test_base + 48 * gib;
    MadeiraAddressScan result;
    check_busy = true;
    madeira_address_scan(&result);
    check_result(&result, false);
    madeira_address_scan_free(&result);
    reject_probe = 1;
    madeira_address_scan(&result);
    check_result(&result, true);
    madeira_address_scan_free(&result);
    reject_probe = 0;
    query_error = 1;
    madeira_address_scan(&result);
    assert(result.query_status == KERN_INVALID_ARGUMENT && !result.probe_count);
    madeira_address_scan_free(&result);
    query_error = 0; query_short = 1;
    madeira_address_scan(&result);
    assert(result.query_status == KERN_INVALID_ARGUMENT && !result.probe_count);
    madeira_address_scan_free(&result);
    query_short = 0; region_error = 1;
    madeira_address_scan(&result);
    assert(result.query_status == KERN_PROTECTION_FAILURE && !result.probe_count);
    madeira_address_scan_free(&result);
    region_error = 0; fail_release = 1;
    madeira_address_scan(&result);
    assert(result.release_status == KERN_FAILURE && result.probe_count == 1);
    assert(result.probes[0].status == KERN_FAILURE);
    assert(result.unreleased_base == test_base && result.unreleased_size == 4 * gib);
    madeira_address_scan_free(&result);
    fail_release = 0; live = 0;
    mapped = released = 0;

    // Build real 64-GiB test space, leaving only two 16-KiB sentinel mappings.
    fake = 0;
    mach_vm_address_t allocation = 0;
    assert(mach_vm_map(mach_task_self(), &allocation, 80 * gib, 0, VM_FLAGS_ANYWHERE,
                       MACH_PORT_NULL, 0, FALSE, VM_PROT_READ | VM_PROT_WRITE,
                       VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE) == KERN_SUCCESS);
    test_base = (allocation + 16 * gib - 1) & ~(16 * gib - 1);
    test_end = test_base + 64 * gib;
    markers[0] = test_base + 4 * gib;
    markers[1] = test_base + 48 * gib;
    *(volatile uint64_t *)(uintptr_t)markers[0] = 0x12345678;
    *(volatile uint64_t *)(uintptr_t)markers[1] = 0xabcdef01;
    assert(mach_vm_deallocate(mach_task_self(), allocation, markers[0] - allocation) == KERN_SUCCESS);
    assert(mach_vm_deallocate(mach_task_self(), markers[0] + vm_page_size,
                             markers[1] - markers[0] - vm_page_size) == KERN_SUCCESS);
    assert(mach_vm_deallocate(mach_task_self(), markers[1] + vm_page_size,
                             allocation + 80 * gib - markers[1] - vm_page_size) == KERN_SUCCESS);
    madeira_address_scan(&result);
    check_result(&result, false);
    assert(*(volatile uint64_t *)(uintptr_t)markers[0] == 0x12345678);
    assert(*(volatile uint64_t *)(uintptr_t)markers[1] == 0xabcdef01);
    madeira_address_scan_free(&result);
    inject_race = true;
    madeira_address_scan(&result);
    check_result(&result, true);
    assert(*(volatile uint64_t *)(uintptr_t)raced_page == 0xfeedface);
    assert(mach_vm_deallocate(mach_task_self(), raced_page, vm_page_size) == KERN_SUCCESS);
    madeira_address_scan_free(&result);
    for (unsigned i = 0; i < 2; i++)
        assert(mach_vm_deallocate(mach_task_self(), markers[i], vm_page_size) == KERN_SUCCESS);
    puts("PASS real Mach 4/8/16-GiB scan, exhaustive aligned blocks, no overwrite, immediate release, failures and concurrent scan");
}
