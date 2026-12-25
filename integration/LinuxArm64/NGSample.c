// SPDX-License-Identifier: GPL-3.0-or-later
#include "NativeGuest.h"
#include "NGSampleData.inc"
#include <string.h>

NGStatus ng_load_sample(NGGuest **out, NGSample id, uint64_t step_limit) {
    if (!out) return NG_INVALID_ELF;
    *out = NULL;
    if ((unsigned)id >= sizeof entries / sizeof entries[0]) return NG_BAD_ENTRY;

    // The seven linked samples differ only in ELF64 e_entry.
    uint8_t image[sizeof sample];
    memcpy(image, sample, sizeof image);
    for (size_t i = 0; i < 8; ++i) image[24 + i] = (uint8_t)(entries[id] >> (8 * i));
    return ng_load(out, image, sizeof image, step_limit);
}
