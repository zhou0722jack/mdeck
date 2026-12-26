// SPDX-License-Identifier: GPL-3.0-or-later
// One process, two fresh guests, one cache. Measure execution including
// publication on first use. Exclude loading, teardown and memory sampling.
#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif
#include "GuestJIT.h"
#include <inttypes.h>
#include <stdio.h>
#include <string.h>

#ifdef _WIN32
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <psapi.h>
#pragma comment(lib, "psapi.lib")
static uint64_t ticks(void) {
    LARGE_INTEGER now;
    return QueryPerformanceCounter(&now) ? (uint64_t)now.QuadPart : 0;
}
static uint64_t frequency(void) {
    LARGE_INTEGER hz;
    return QueryPerformanceFrequency(&hz) ? (uint64_t)hz.QuadPart : 0;
}
static uint64_t peak_bytes(void) {
    PROCESS_MEMORY_COUNTERS m;
    return GetProcessMemoryInfo(GetCurrentProcess(), &m, sizeof m)
         ? (uint64_t)m.PeakWorkingSetSize : 0;
}
#else
#include <sys/resource.h>
#include <time.h>
static uint64_t ticks(void) {
    struct timespec t;
    if (clock_gettime(CLOCK_MONOTONIC, &t)) return 0;
    return (uint64_t)t.tv_sec * UINT64_C(1000000000) + t.tv_nsec;
}
static uint64_t frequency(void) { return UINT64_C(1000000000); }
static uint64_t peak_bytes(void) {
    struct rusage usage;
    if (getrusage(RUSAGE_SELF, &usage)) return 0;
#ifdef __APPLE__
    return (uint64_t)usage.ru_maxrss;
#else
    return (uint64_t)usage.ru_maxrss * 1024;
#endif
}
#endif

static int measure(NGJITCache *cache) {
    NGGuest *guest = NULL;
    NGStatus status = ng_load_sample(&guest, NG_P36, 10000000);
    if (status != NG_RUNNING) {
        fprintf(stderr, "P3.6 load failed (%d)\n", status);
        return 1;
    }
    ng_jit_attach(guest, cache);
    const uint64_t hz = frequency();
    const NGJITStats before = ng_jit_stats(cache);
    const uint64_t start = ticks();
    while (status == NG_RUNNING) status = ng_run(guest, 16384);
    const uint64_t end = ticks();
    const NGJITStats after = ng_jit_stats(cache);
    const NGReport *r = ng_report(guest);
    if (!start || end <= start || !hz || status != NG_EXITED ||
        r->exit_code != 42 || r->stderr_size || !r->steps) {
        fprintf(stderr, "P3.6 invalid run (status=%d exit=%d steps=%" PRIu64 ")\n",
                status, r->exit_code, r->steps);
        ng_free(guest);
        return 1;
    }

    printf("{\"elapsedTicks\":%" PRIu64 ",\"ticksPerSecond\":%" PRIu64
           ",\"steps\":%" PRIu64 ",\"peakBytes\":%" PRIu64
           ",\"exit\":%d,\"stdoutHex\":\"",
           end - start, hz, r->steps, peak_bytes(), r->exit_code);
    for (size_t i = 0; i < r->output_size; ++i) printf("%02x", (unsigned)r->output[i]);
    printf("\"");
#define FIELD(k) printf(",\"" #k "\":%" PRIu64, after.k - before.k)
    FIELD(compiled);
    FIELD(hits);
    FIELD(instructions);
    FIELD(vector_instructions);
    FIELD(memory_instructions);
    FIELD(branches);
    FIELD(syscalls);
    FIELD(links);
    FIELD(fallback);
    FIELD(rejected);
#undef FIELD
    puts("}");
    ng_jit_attach(guest, NULL);
    ng_free(guest);
    return 0;
}

int main(int argc, char **argv) {
    if (argc != 2 || (strcmp(argv[1], "jit") && strcmp(argv[1], "interpreter"))) return 2;
    NGJITCache *cache = NULL;
    if (!strcmp(argv[1], "jit")) {
        cache = ng_jit_create_host();
        if (!cache) {
            fprintf(stderr, "Host JIT publisher unavailable; no JIT comparison\n");
            return 3;
        }
    }
    int failed = measure(cache) || measure(cache);
    ng_jit_free(cache);
    return failed;
}
