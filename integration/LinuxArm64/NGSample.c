// SPDX-License-Identifier: GPL-3.0-or-later
#include "NativeGuest.h"
#include "NGSampleData.inc"
#include "NGIOSample.inc"
#include "NGJITSample.inc"
#include <string.h>

NGStatus ng_load_sample(NGGuest **out, NGSample id, uint64_t step_limit) {
    if (!out) return NG_INVALID_ELF;
    *out = NULL;
    if (id == NG_P36) {
        const char *args[] = {"/bin/p36"};
        return ng_load_program(out, jit_sample, sizeof jit_sample, step_limit, 1, args);
    }
    if (id == NG_P35_IO) {
        const char *args[] = {"/bin/p35-io"};
        return ng_load_program(out, io_sample, sizeof io_sample, step_limit, 1, args);
    }
    if ((unsigned)id >= sizeof entries / sizeof entries[0]) return NG_BAD_ENTRY;

    // The linked samples differ only in ELF64 e_entry.
    uint8_t image[sizeof sample];
    memcpy(image, sample, sizeof image);
    for (size_t i = 0; i < 8; ++i) image[24 + i] = (uint8_t)(entries[id] >> (8 * i));
    return ng_load(out, image, sizeof image, step_limit);
}
