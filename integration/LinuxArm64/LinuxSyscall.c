// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"

// Linux arm64 numbers and negative errno values are independent of the host.
NGStatus ng_syscall(NGGuest *g) {
    NGReport *r = &g->report;
    uint32_t nr = (uint32_t)g->x[8];
    switch (nr) {
    case 64: { // write: capture stdout only, never pass guest descriptors to the host
        uint64_t count = g->x[2];
        if ((uint32_t)g->x[0] != 1) {
            g->x[0] = (uint64_t)-9;  // EBADF
        } else if (count > sizeof r->output - r->output_size) {
            g->x[0] = (uint64_t)-27; // EFBIG
        } else if (count && !ng_read(g, g->x[1], r->output + r->output_size,
                                     (size_t)count, NG_R)) {
            g->x[0] = (uint64_t)-14; // EFAULT
        } else {
            r->output_size += (size_t)count;
            g->x[0] = count;
        }
        return NG_RUNNING;
    }
    case 93: // exit
    case 94: // exit_group (one thread)
        r->exit_code = (int)(g->x[0] & 255);
        return NG_EXITED;
    default:
        r->last_unknown_syscall = nr;
        g->x[0] = (uint64_t)-38; // ENOSYS
        return NG_RUNNING;
    }
}
