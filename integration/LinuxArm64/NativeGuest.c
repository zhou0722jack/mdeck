// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef _DEFAULT_SOURCE
#define _DEFAULT_SOURCE
#endif
#include "NGInternal.h"
#include <stdlib.h>
#include "GuestJIT.inc"
#include "GuestPublisher.inc"

NGStatus ng_load(NGGuest **out, const uint8_t *elf, size_t size, uint64_t step_limit) {
    if (!out) return NG_INVALID_ELF;
    *out = NULL;
    if (!elf) return NG_INVALID_ELF;
    NGGuest *g = calloc(1, sizeof *g);
    if (!g) return NG_NO_MEMORY;
    NGStatus status = ng_load_elf(g, elf, size);
    if (status != NG_RUNNING) {
        ng_free(g);
        return status;
    }
    g->step_limit = step_limit;
    g->pid = g->tid = 1;
    g->report.exit_code = -1;
    *out = g;
    return NG_RUNNING;
}

void ng_free(NGGuest *g) {
    if (!g) return;
    ng_process_destroy(g);
    ng_thread_destroy(g);
    ng_fs_destroy(g);
    ng_free_pages(g);
    free(g);
}

const NGReport *ng_report(const NGGuest *g) {
    return &g->report;
}

void ng_cancel(NGGuest *g) {
    if (g->report.status == NG_RUNNING) g->report.status = NG_CANCELLED;
}

NGStatus ng_run(NGGuest *g, uint32_t slice) {
    NGReport *r = &g->report;
    while (r->status == NG_RUNNING && slice != 0 && r->steps < g->step_limit) {
        ng_futex_expire(g);
        ng_signal_pending(g);
        if (r->status != NG_RUNNING) break;
        if (g->children && ng_process_tick(g)) {
            if (g->yield_network) {
                g->yield_network = false;
                break;
            }
            ++r->steps;
            --slice;
            continue;
        }
        if (g->futex_waiting || (g->retry && !g->threads && !g->parent && !g->children)) {
            if (ng_net_wait(g)) break;
            if (ng_timer_skip(g)) continue;
            r->status = NG_THREAD_DEADLOCK;
            break;
        }
        if (g->jit && ng_jit_step(g, &slice)) continue;
        uint8_t b[4];
        r->instruction = 0;
        if ((r->pc & 3) || !ng_read(g, r->pc, b, sizeof b, NG_X)) {
            r->status = NG_FETCH_FAULT;
            ng_process_progress(g);
            break;
        }
        r->instruction = (uint32_t)b[0] | ((uint32_t)b[1] << 8) |
                         ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24);
        ++r->steps;
        --slice;
        g->retry = false;
        if (g->jit) ++g->jit->stats.fallback;
        r->status = ng_execute(g, r->instruction);
        if (g->children || g->parent) ng_process_progress(g);
        if (r->status == NG_RUNNING && g->threads && !ng_thread_tick(g))
            r->status = NG_THREAD_DEADLOCK;
    }
    if (r->status == NG_RUNNING && r->steps == g->step_limit)
        r->status = NG_STEP_LIMIT;
    return r->status;
}
