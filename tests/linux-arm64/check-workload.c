// SPDX-License-Identifier: GPL-3.0-or-later
#include "GuestJIT.h"
#include <assert.h>
#include <stdio.h>
#include <string.h>

enum { STEPS = 1000034 };
static const char expected[] = "p36 jit workload ok\n";

static void workload(NGJITCache *cache, uint32_t slice, uint64_t budget) {
    NGGuest *guest = NULL;
    assert(ng_load_sample(&guest, NG_P36, budget) == NG_RUNNING);
    ng_jit_attach(guest, cache);
    const NGReport *r = ng_report(guest);
    while (r->status == NG_RUNNING) {
        uint64_t before = r->steps;
        ng_run(guest, slice);
        assert(r->steps > before && r->steps - before <= slice && r->steps <= budget);
    }
    assert(r->steps == budget && !r->stderr_size && !r->last_unknown_syscall);
    if (budget == STEPS) {
        assert(r->status == NG_EXITED && r->exit_code == 42);
        assert(r->output_size == sizeof expected - 1);
        assert(!memcmp(r->output, expected, sizeof expected - 1));
    } else {
        assert(r->status == NG_STEP_LIMIT && !r->output_size);
    }
    ng_jit_attach(guest, NULL);
    ng_free(guest);
}

int main(void) {
    workload(NULL, 4096, STEPS);
    NGJITCache *cache = ng_jit_create_host();
    if (!cache) {
        puts("SKIP: P3.6 interpreter passed, no host JIT publisher");
        return 0;
    }
    // Reuse the same cache across fresh sessions. A slice can end inside
    // each scalar, memory and vector group or just before the branch.
    const unsigned slices[] = {1, 2, 7, 16, 31, 127, 4096, STEPS};
    for (size_t i = 0; i < sizeof slices / sizeof *slices; ++i)
        workload(cache, slices[i], STEPS);
    for (unsigned tail = 0; tail < 16; ++tail)
        workload(cache, 128, 8 + 16 * 3 + tail);
    NGJITStats stats = ng_jit_stats(cache);
    if (stats.instructions) {
        assert(stats.compiled && stats.hits && stats.vector_instructions >= 62500 * 3);
        assert(stats.memory_instructions >= 62500 * 3 && stats.branches >= 62500);
        assert(stats.links && stats.syscalls);
        puts("PASS: P3.6 scalar, vector, memory, branch and syscall workload across 8 slice sizes");
    } else {
        assert(stats.rejected);
        puts("SKIP: P3.6 workload passed via fallback, host denied native code");
    }
    ng_jit_free(cache);
    return 0;
}
