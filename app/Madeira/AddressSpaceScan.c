// SPDX-License-Identifier: GPL-3.0-or-later
#include "AddressSpaceScan.h"
#include <mach/mach.h>
#include <mach/vm_region.h>
#include <pthread.h>
#include <stdlib.h>
#include <string.h>

// The iOS SDK omits mach_vm.h, although libsystem_kernel exports these APIs.
extern kern_return_t mach_vm_region(vm_map_t, mach_vm_address_t *, mach_vm_size_t *,
                                    vm_region_flavor_t, vm_region_info_t,
                                    mach_msg_type_number_t *, mach_port_t *);
extern kern_return_t mach_vm_map(vm_map_t, mach_vm_address_t *, mach_vm_size_t,
                                 mach_vm_offset_t, int, mem_entry_name_port_t,
                                 memory_object_offset_t, boolean_t, vm_prot_t,
                                 vm_prot_t, vm_inherit_t);
extern kern_return_t mach_vm_deallocate(vm_map_t, mach_vm_address_t, mach_vm_size_t);

static const uint64_t minimum_gap = UINT64_C(4) << 30;
static pthread_mutex_t scan_lock = PTHREAD_MUTEX_INITIALIZER;

static int append_range(MadeiraAddressScan *result, uint64_t base, uint64_t end)
{
    if (end <= base || end - base < minimum_gap) return KERN_SUCCESS;
    if (result->range_count >= SIZE_MAX / sizeof(*result->ranges))
        return KERN_RESOURCE_SHORTAGE;
    size_t count = result->range_count + 1;
    MadeiraAddressRange *ranges = realloc(result->ranges, count * sizeof(*ranges));
    if (!ranges) return KERN_RESOURCE_SHORTAGE;
    result->ranges = ranges;
    ranges[result->range_count++] = (MadeiraAddressRange){base, end - base};
    return KERN_SUCCESS;
}

static int collect_ranges(MadeiraAddressScan *result)
{
    uint64_t cursor = result->min_address;
    while (cursor < result->max_address) {
        mach_vm_address_t address = cursor;
        mach_vm_size_t size = 0;
        vm_region_basic_info_data_64_t info;
        mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
        mach_port_t object = MACH_PORT_NULL;
        int status = mach_vm_region(mach_task_self(), &address, &size,
                                   VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info,
                                   &count, &object);
        if (object != MACH_PORT_NULL) mach_port_deallocate(mach_task_self(), object);
        if (status == KERN_INVALID_ADDRESS)
            return append_range(result, cursor, result->max_address);
        if (status != KERN_SUCCESS) return status;
        if (!size || address > UINT64_MAX - size || address + size <= cursor)
            return KERN_FAILURE;
        uint64_t gap_end = address < result->max_address ? address : result->max_address;
        status = append_range(result, cursor, gap_end);
        if (status != KERN_SUCCESS) return status;
        result->region_count++;
        cursor = address + size;
    }
    return KERN_SUCCESS;
}

static int probe_range(MadeiraAddressScan *result, uint64_t base, uint64_t size)
{
    if (result->probe_count >= SIZE_MAX / sizeof(*result->probes))
        return KERN_RESOURCE_SHORTAGE;
    size_t count = result->probe_count + 1;
    MadeiraAddressProbe *probes = realloc(result->probes, count * sizeof(*probes));
    if (!probes) return KERN_RESOURCE_SHORTAGE;
    result->probes = probes;
    mach_vm_address_t address = base;
    int status = mach_vm_map(mach_task_self(), &address, size, 0, VM_FLAGS_FIXED,
                             MACH_PORT_NULL, 0, FALSE, VM_PROT_NONE,
                             VM_PROT_READ | VM_PROT_WRITE, VM_INHERIT_NONE);
    probes[result->probe_count++] = (MadeiraAddressProbe){base, size, status};
    if (status != KERN_SUCCESS) return KERN_SUCCESS;

    int release = mach_vm_deallocate(mach_task_self(), address, size);
    if (release != KERN_SUCCESS) {
        probes[result->probe_count - 1].status = release;
        result->release_status = release;
        result->unreleased_base = address;
        result->unreleased_size = size;
        return release;
    }
    if (address != base) {
        probes[result->probe_count - 1].status = KERN_FAILURE;
        return KERN_FAILURE;
    }
    return KERN_SUCCESS;
}

void madeira_address_scan(MadeiraAddressScan *result)
{
    memset(result, 0, sizeof(*result));
    if (pthread_mutex_trylock(&scan_lock)) {
        result->busy = true;
        result->query_status = KERN_FAILURE;
        return;
    }
    task_vm_info_data_t info = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    result->query_status = task_info(mach_task_self(), TASK_VM_INFO,
                                    (task_info_t)&info, &count);
    if (result->query_status != KERN_SUCCESS) goto done;
    if (count < TASK_VM_INFO_REV2_COUNT || info.max_address <= info.min_address) {
        result->query_status = KERN_INVALID_ARGUMENT;
        goto done;
    }
    result->min_address = info.min_address;
    result->max_address = info.max_address;
    result->query_status = collect_ranges(result);
    if (result->query_status != KERN_SUCCESS) goto done;

    for (unsigned gib = 4; gib <= 16; gib *= 2) {
        uint64_t size = (uint64_t)gib << 30;
        for (size_t i = 0; i < result->range_count; i++) {
            uint64_t low = result->ranges[i].base;
            uint64_t end = low + result->ranges[i].size;
            if (low > UINT64_MAX - (size - 1)) continue;
            uint64_t base = (low + size - 1) & ~(size - 1);
            while (base < end && size <= end - base) {
                result->probe_status = probe_range(result, base, size);
                if (result->probe_status != KERN_SUCCESS) goto done;
                base += size;
            }
        }
    }
done:
    pthread_mutex_unlock(&scan_lock);
}

void madeira_address_scan_free(MadeiraAddressScan *result)
{
    free(result->ranges);
    free(result->probes);
    result->ranges = NULL;
    result->probes = NULL;
}
