// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef MADEIRA_ADDRESS_SPACE_SCAN_H
#define MADEIRA_ADDRESS_SPACE_SCAN_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint64_t base, size;
} MadeiraAddressRange;

typedef struct {
    uint64_t base, size;
    int32_t status;
} MadeiraAddressProbe;

typedef struct {
    uint64_t min_address, max_address;
    size_t region_count, range_count, probe_count;
    MadeiraAddressRange *ranges;
    MadeiraAddressProbe *probes;
    int32_t query_status, probe_status, release_status;
    uint64_t unreleased_base, unreleased_size;
    bool busy;
} MadeiraAddressScan;

// Query the current process, then test every size-aligned 4/8/16 GiB block
// inside each unmapped gap. One PROT_NONE/max-RW reservation at a time,
// VM_FLAGS_FIXED without overwrite, immediately deallocated after success.
// Results describe individual probes at their respective times, not a set
// of reservations that can necessarily be held simultaneously.
void madeira_address_scan(MadeiraAddressScan *result);
void madeira_address_scan_free(MadeiraAddressScan *result);

#endif
