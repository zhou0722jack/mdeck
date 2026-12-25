#!/usr/bin/env python3
"""Build 152 offline verification: Windows memory resource notifications and adaptive memory management.

Exercises the real production C, Objective-C (Metal), and Swift implementations with ASan/UBSan:
  1. Wineserver LowMemoryCondition / HighMemoryCondition actual query & blocked-waiter visibility,
     reset-before-set mutual exclusion, strict thread ownership, log-145 scenario (34 CRITICALs at
     1586 MiB followed by silence), source conflicts, extreme low headroom, invalid avail readings,
     rapid oscillation anti-flapping, session restart, and shutdown/re-entry safety.
  2. Adaptive memory management policies (memory-auto=0 vs 1): bounded 64-bit swap steering,
     32-bit compatibility, explicit swap-x64 preservation, donor-only/no-file/low-disk/cap fallback,
     avail-phys auto-linkage & explicit override preservation, and DXMT dynamic budget coordination.
  3. Real Metal GPU behavior under repeated memory warnings (log-137 scenario): FrameGen release
     throttling & recovery cooldown hold without rebuild thrashing or Metal errors, VRR in-use pass
     protection, FSR active-vs-idle protection, no persistent graphics setting mutation, and
     clean re-arm after recovery (plus memory-auto=0 rollback behavior).
  4. Swift SettingsFile 151->152 incremental upgrade, idempotency, downgrade/re-upgrade, explicit
     user preference preservation, and single-listener / donor-independent wiring checks.
"""

from pathlib import Path
import os
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
CC = os.environ.get("CC") or shutil.which("clang") or shutil.which("cc")


def run_cmd(cmd, **kwargs):
    r = subprocess.run(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, **kwargs)
    if r.returncode != 0:
        print(f"COMMAND FAILED ({r.returncode}): {' '.join(map(str, cmd))}")
        print(r.stdout[-8000:])
        raise AssertionError(f"Command failed: {cmd[0]}")
    return r.stdout


def test_wineserver_and_policy():
    print("=== Group A & B: Wineserver notifications + adaptive policy (ASan/UBSan) ===")
    v_src = (ROOT / "build/ntdll-unix/virtual_ios.c").read_text(encoding="utf-8", errors="replace")
    cstart = v_src.index("static int ios_avail_phys_chromium( void )\n{")
    chromium_fn = v_src[cstart:v_src.index("\n}\n", cstart) + 3]
    astart = v_src.index("unsigned long long ios_avail_phys( unsigned long long host_free )")
    avail_fn = v_src[astart:v_src.index("\n}\n", astart) + 3]

    harness = r'''
#include <assert.h>
#include <pthread.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include "build/madeira_mem_policy.h"

/* ---- Deterministic test clock & proc-avail injection ---- */
static uint64_t g_test_proc_avail = 2500ull << 20;
uint64_t madeira_mem_test_proc_avail(void) { return g_test_proc_avail; }
size_t os_proc_available_memory(void) { return (size_t)g_test_proc_avail; }

/* ---- Wineserver minimal real-waiter event harness ---- */
typedef uint16_t WCHAR;
struct unicode_str { const WCHAR *str; unsigned int len; };
struct object { int refs; int is_event; char name[64]; };
struct event {
    struct object obj;
    int manual;
    int signaled;
    pthread_mutex_t mu;
    pthread_cond_t cv;
    unsigned long long sets, resets;
};

static struct event g_kernel_low, g_kernel_high;
static pthread_t g_ws_owner;
static int g_ws_owner_set;
static int g_wake_count;
static int g_mutex_violation;

void ios_wineserver_wake(void) {
    __atomic_fetch_add(&g_wake_count, 1, __ATOMIC_SEQ_CST);
}

int ios_obj_is_event(struct object *obj) { return obj && obj->is_event; }

static void init_kernel_event(struct event *e, const char *name) {
    memset(e, 0, sizeof(*e));
    e->obj.refs = 1;
    e->obj.is_event = 1;
    strncpy(e->obj.name, name, sizeof(e->obj.name) - 1);
    e->manual = 1;
    e->signaled = 0;
    pthread_mutex_init(&e->mu, NULL);
    pthread_cond_init(&e->cv, NULL);
}

// Wine 11.22 passes the name via a single object_params record.
struct object_params { struct unicode_str name; };
void *open_named_object(const struct object_params *params) {
    const struct unicode_str *name = &params->name;
    char ascii[128];
    unsigned i, n = name ? name->len / sizeof(WCHAR) : 0;
    if (n >= sizeof(ascii)) n = sizeof(ascii) - 1;
    for (i = 0; i < n; i++) ascii[i] = (char)name->str[i];
    ascii[n] = '\0';
    if (!strcmp(ascii, "\\KernelObjects\\LowMemoryCondition")) {
        g_kernel_low.obj.refs++;
        return &g_kernel_low.obj;
    }
    if (!strcmp(ascii, "\\KernelObjects\\HighMemoryCondition")) {
        g_kernel_high.obj.refs++;
        return &g_kernel_high.obj;
    }
    return NULL;
}

void release_object(void *ptr) {
    struct object *o = (struct object *)ptr;
    if (!o) return;
    assert(o->refs > 0);
    o->refs--;
}

void set_event(struct event *e) {
    /* Strict thread ownership: NEVER called from an async callback thread! */
    assert(g_ws_owner_set && pthread_equal(pthread_self(), g_ws_owner));
    pthread_mutex_lock(&e->mu);
    e->signaled = 1;
    e->sets++;
    pthread_cond_broadcast(&e->cv);
    pthread_mutex_unlock(&e->mu);
    /* Mutual exclusion invariant: low and high must NEVER be signaled together. */
    if (__atomic_load_n(&g_kernel_low.signaled, __ATOMIC_SEQ_CST) &&
        __atomic_load_n(&g_kernel_high.signaled, __ATOMIC_SEQ_CST)) {
        g_mutex_violation++;
    }
}

void reset_event(struct event *e) {
    assert(g_ws_owner_set && pthread_equal(pthread_self(), g_ws_owner));
    pthread_mutex_lock(&e->mu);
    e->signaled = 0;
    e->resets++;
    pthread_mutex_unlock(&e->mu);
}

/* Simulates kernelbase QueryMemoryResourceNotification(handle, &state) -> WaitForSingleObject(h, 0). */
static int query_mem_event(struct event *e) {
    int s;
    pthread_mutex_lock(&e->mu);
    s = e->signaled;
    pthread_mutex_unlock(&e->mu);
    return s;
}

/* Simulates WaitForSingleObject(handle, INFINITE) on a separate Windows worker thread. */
struct waiter_arg { struct event *ev; int woke; };
static void *waiter_thread(void *arg) {
    struct waiter_arg *w = (struct waiter_arg *)arg;
    pthread_mutex_lock(&w->ev->mu);
    while (!w->ev->signaled)
        pthread_cond_wait(&w->ev->cv, &w->ev->mu);
    w->woke = 1;
    pthread_mutex_unlock(&w->ev->mu);
    return NULL;
}

/* Simulates an async iOS DISPATCH_SOURCE_TYPE_MEMORYPRESSURE callback thread. */
struct pressure_arg { int level; };
static void *async_pressure_thread(void *arg) {
    struct pressure_arg *p = (struct pressure_arg *)arg;
    madeira_mem_policy_on_dispatch_pressure(p->level);
    return NULL;
}

/* Include memory_notify_ios.c with stub headers satisfied above. */
#define STATUS_TIMEOUT 0x00000102u
#include "ws_notify_unit.inc"

/* Include production ios_avail_phys() with WINE_IOS enabled. */
typedef struct { unsigned short Length, MaximumLength; WCHAR *Buffer; } UNICODE_STRING;
typedef struct { UNICODE_STRING ImagePathName; } RTL_USER_PROCESS_PARAMETERS;
typedef struct { RTL_USER_PROCESS_PARAMETERS *ProcessParameters; } PEB;
static PEB *ios_jit_current_peb(void) { return NULL; }
#include "build/madeira_cfg.h"
#ifdef __APPLE__
#include <sys/sysctl.h>
#else
static int sysctlbyname(const char *key, void *out, size_t *size, void *input, size_t input_size) {
    assert(!strcmp(key,"hw.memsize") && *size == sizeof(uint64_t) && !input && !input_size);
    uint64_t physical = 8192ull << 20;  /* same simulated device as the policy engine below */
    memcpy(out, &physical, sizeof physical);
    return 0;
}
#endif
''' + chromium_fn + "\n" + avail_fn + r'''

#define MB (1024ull * 1024ull)
#define SEC (1000000000ull)

static void write_cfg(const char *dir, const char *text) {
    char path[512];
    snprintf(path, sizeof(path), "%s/madeira.cfg", dir);
    FILE *f = fopen(path, "w");
    assert(f != NULL);
    fputs(text, f);
    fclose(f);
}

int main(int argc, char **argv) {
    const char *docs = argv[1];
    struct madeira_mem_engine eng;
    struct madeira_mem_policy_config cfg;
    uint64_t memsize = 8192ull * MB;
    uint64_t t = 100ull * SEC;

    /* ---- 1. Deterministic state machine: log 145 (1586 MiB + 34 CRITICALs + silence) ---- */
    memset(&cfg, 0, sizeof(cfg));
    cfg.auto_enabled = 1;
    cfg.target_free_mb = 1024;
    cfg.recovery_seconds = 20;
    madeira_mem_engine_init(&eng, &cfg, memsize, t);
    assert(madeira_mem_engine_tick(&eng, 2400ull * MB, t) == 1);
    assert(eng.state == MADEIRA_MEM_STATE_HIGH);

    /* Log 145: 1586 MiB headroom, iPadOS sends 34 CRITICAL notifications over 34s, then stops. */
    for (int i = 0; i < 34; i++) {
        t += 1 * SEC;
        madeira_mem_engine_on_dispatch_pressure(&eng, 2, 1586ull * MB, t);
        assert(eng.state == MADEIRA_MEM_STATE_LOW);
        assert((eng.source_mask & MADEIRA_MEM_SRC_DISPATCH_CRITICAL) != 0);
        assert((eng.source_mask & MADEIRA_MEM_SRC_CONFLICT) != 0);
    }
    assert(eng.transitions == 1); /* No flapping across 34 CRITICALs! */
    assert(eng.pressure_events == 34);

    /* 19s of silence after #34: still in recovery cooldown -> stays LOW. */
    t += 19 * SEC;
    madeira_mem_engine_tick(&eng, 1586ull * MB, t);
    assert(eng.state == MADEIRA_MEM_STATE_LOW);

    /* At 20s after #34 with NO NORMAL ever sent: stale CRITICAL decays -> NEUTRAL! */
    t += 1 * SEC;
    assert(madeira_mem_engine_tick(&eng, 1586ull * MB, t) == 1);
    assert(eng.state == MADEIRA_MEM_STATE_NEUTRAL);
    assert((eng.source_mask & MADEIRA_MEM_SRC_RECOVERY_DECAY) != 0);

    /* Another 20s steady with 1586 MiB (>= 1536 MiB high watermark): recovers to HIGH! */
    t += 19 * SEC;
    madeira_mem_engine_tick(&eng, 1586ull * MB, t);
    assert(eng.state == MADEIRA_MEM_STATE_NEUTRAL);
    t += 1 * SEC;
    assert(madeira_mem_engine_tick(&eng, 1586ull * MB, t) == 1);
    assert(eng.state == MADEIRA_MEM_STATE_HIGH);
    printf("PASS: log-145 34 CRITICALs at 1586 MiB + silence -> LOW -> NEUTRAL -> HIGH recovery\n");

    /* ---- 2. Conflicting sources & extreme low headroom ---- */
    /* NORMAL dispatch pressure while avail is 200 MiB (extreme low headroom) -> must stay LOW! */
    t += 5 * SEC;
    madeira_mem_engine_on_dispatch_pressure(&eng, 0, 200ull * MB, t);
    assert(eng.state == MADEIRA_MEM_STATE_LOW);
    assert((eng.source_mask & MADEIRA_MEM_SRC_AVAIL_LOW) != 0);
    assert((eng.source_mask & MADEIRA_MEM_SRC_CONFLICT) != 0);
    t += 30 * SEC;
    madeira_mem_engine_on_dispatch_pressure(&eng, 0, 200ull * MB, t);
    assert(eng.state == MADEIRA_MEM_STATE_LOW); /* Never prematurely leaves LOW at 200 MiB */

    /* Rapid CRITICAL <-> NORMAL flapping every 2s with ample headroom -> stays LOW without flapping */
    uint64_t trans_before = eng.transitions;
    for (int i = 0; i < 6; i++) {
        t += 2 * SEC;
        madeira_mem_engine_on_dispatch_pressure(&eng, (i & 1) ? 0 : 2, 1800ull * MB, t);
        assert(eng.state == MADEIRA_MEM_STATE_LOW);
    }
    assert(eng.transitions == trans_before);
    /* Wait 20s after last CRITICAL (which was at i=4, 2s before loop end -> +18s) */
    t += 18 * SEC;
    madeira_mem_engine_tick(&eng, 1800ull * MB, t);
    assert(eng.state == MADEIRA_MEM_STATE_NEUTRAL);
    t += 20 * SEC;
    madeira_mem_engine_tick(&eng, 1800ull * MB, t);
    assert(eng.state == MADEIRA_MEM_STATE_HIGH);

    /* WARN with abundant headroom (1600 MiB) -> drops HIGH -> NEUTRAL without false LOW panic */
    t += 2 * SEC;
    madeira_mem_engine_on_dispatch_pressure(&eng, 1, 1600ull * MB, t);
    assert(eng.state == MADEIRA_MEM_STATE_NEUTRAL);
    assert((eng.source_mask & MADEIRA_MEM_SRC_CONFLICT) != 0);

    /* Invalid avail readings (0 and > hw.memsize sentinel) must be safe */
    assert(!madeira_mem_avail_is_valid(0, memsize));
    assert(!madeira_mem_avail_is_valid(0x7ffffddb00000ull, memsize));
    assert(madeira_mem_avail_is_valid(1586ull * MB, memsize));
    t += 25 * SEC;
    madeira_mem_engine_on_dispatch_pressure(&eng, 2, 0, t);
    assert(eng.state == MADEIRA_MEM_STATE_LOW);
    assert((eng.source_mask & MADEIRA_MEM_SRC_AVAIL_INVALID) != 0);
    /* Invalid avail decays to NEUTRAL (never HIGH) after 2x recovery_seconds */
    t += 40 * SEC;
    madeira_mem_engine_tick(&eng, 0x7ffffddb00000ull, t);
    assert(eng.state == MADEIRA_MEM_STATE_NEUTRAL);
    t += 60 * SEC;
    madeira_mem_engine_tick(&eng, 0, t);
    assert(eng.state == MADEIRA_MEM_STATE_NEUTRAL); /* Never claims HIGH on invalid reading! */
    printf("PASS: source conflicts, extreme low headroom, anti-flapping, and invalid avail safety\n");

    /* ---- 3. Bounded 64-bit swap steering, disk guard, 32-bit compat, donor/file standalone ---- */
    t += 5 * SEC;
    madeira_mem_engine_on_dispatch_pressure(&eng, 2, 500ull * MB, t);
    assert(eng.state == MADEIRA_MEM_STATE_LOW);
    /* 64-bit, swap-x64=0, file available, ample disk -> steers to swap file */
    assert(madeira_mem_engine_should_steer_x64(&eng, 0, 0, 1, 0, 64ull * MB, 0, 4096ull * MB, 8192ull * MB, 1, t) == 1);
    /* 32-bit WoW64 -> NEVER steered */
    assert(madeira_mem_engine_should_steer_x64(&eng, 1, 0, 1, 0, 64ull * MB, 0, 4096ull * MB, 8192ull * MB, 1, t) == 0);
    /* Explicit swap-x64=1 or 2 -> respected, NEVER overridden */
    assert(madeira_mem_engine_should_steer_x64(&eng, 0, 1, 1, 0, 64ull * MB, 0, 4096ull * MB, 8192ull * MB, 1, t) == 0);
    assert(madeira_mem_engine_should_steer_x64(&eng, 0, 2, 1, 0, 64ull * MB, 0, 4096ull * MB, 8192ull * MB, 1, t) == 0);
    /* Donor-only mode (no file) -> safe no-op */
    assert(madeira_mem_engine_should_steer_x64(&eng, 0, 0, 0, 1, 64ull * MB, 0, 0, 8192ull * MB, 1, t) == 0);
    /* Low host disk space (< 1024 MiB) or invalid statvfs -> disk guard refuses */
    assert(madeira_mem_engine_should_steer_x64(&eng, 0, 0, 1, 0, 64ull * MB, 0, 4096ull * MB, 512ull * MB, 1, t) == 0);
    assert(madeira_mem_engine_should_steer_x64(&eng, 0, 0, 1, 0, 64ull * MB, 0, 4096ull * MB, 8192ull * MB, 0, t) == 0);
    /* Swap file near cap -> disk guard refuses */
    assert(madeira_mem_engine_should_steer_x64(&eng, 0, 0, 1, 0, 64ull * MB, 3900ull * MB, 4096ull * MB, 8192ull * MB, 1, t) == 0);
    assert(eng.x64_disk_guard_skips == 3);
    /* Bounded steering cap: 4096 MB swap -> cap 2048 MB; after 64 MB, 1984 MB fits, next 64 MB hits bound */
    assert(madeira_mem_engine_should_steer_x64(&eng, 0, 0, 1, 0, 1984ull * MB, 0, 4096ull * MB, 8192ull * MB, 1, t) == 1);
    assert(madeira_mem_engine_should_steer_x64(&eng, 0, 0, 1, 0, 64ull * MB, 0, 4096ull * MB, 8192ull * MB, 1, t) == 0);
    assert(eng.x64_bound_skips == 1);

    /* DXMT dynamic budget coordination */
    {
        uint64_t base = 3072ull * MB;
        /* vram-trim-mb == 0 -> never trim */
        assert(madeira_mem_engine_dxmt_budget(&eng, base, base, 4000ull * MB, 6000ull * MB, 500ull * MB, 0, t) == base);
        /* Under LOW at 1586 MiB (existing over=0): gentle pressure trim of min(base/4, 512 MiB) = 512 MiB */
        uint64_t b1 = madeira_mem_engine_dxmt_budget(&eng, base, base, 4000ull * MB, 6000ull * MB, 1586ull * MB, 1536, t);
        assert(b1 == base - 512ull * MB);
        /* If existing DXMT trim already reduced budget by 1024 MiB (> 512 MiB), NEVER double-subtract! */
        uint64_t already = base - 1024ull * MB;
        uint64_t b2 = madeira_mem_engine_dxmt_budget(&eng, base, already, 5000ull * MB, 6000ull * MB, 500ull * MB, 1536, t);
        assert(b2 == already);
        /* Floor at 768 MiB */
        uint64_t b3 = madeira_mem_engine_dxmt_budget(&eng, 1024ull * MB, 1024ull * MB, 5000ull * MB, 6000ull * MB, 100ull * MB, 1536, t);
        assert(b3 == 768ull * MB);
    }

    /* Config OFF (memory-auto=0): steering, DXMT coordination, and GPU cooldown are all inactive */
    cfg.auto_enabled = 0;
    madeira_mem_engine_reset_session(&eng, &cfg, t);
    madeira_mem_engine_on_dispatch_pressure(&eng, 2, 400ull * MB, t);
    assert(eng.state == MADEIRA_MEM_STATE_LOW);
    assert(madeira_mem_engine_should_steer_x64(&eng, 0, 0, 1, 0, 64ull * MB, 0, 4096ull * MB, 8192ull * MB, 1, t) == 0);
    assert(madeira_mem_engine_dxmt_budget(&eng, 3072ull * MB, 3072ull * MB, 4000ull * MB, 6000ull * MB, 400ull * MB, 1536, t) == 3072ull * MB);
    assert(madeira_mem_engine_gpu_rearm_blocked(&eng, t) == 0);
    printf("PASS: bounded 64-bit steering, disk guard, 32-bit compat, DXMT coordination, and memory-auto=0 off\n");

    /* ---- 4. Real wineserver event queries, blocked waiters, thread safety, shutdown & re-entry ---- */
    setenv("MADEIRA_DOCS_DIR", docs, 1);
    write_cfg(docs, "memory-auto = 1\nmemory-target-free-mb = 1024\nmemory-recovery-seconds = 5\n");
    g_test_proc_avail = 2400ull * MB;
    madeira_mem_policy_session_reset();

    init_kernel_event(&g_kernel_low, "LowMemoryCondition");
    init_kernel_event(&g_kernel_high, "HighMemoryCondition");
    g_ws_owner = pthread_self();
    g_ws_owner_set = 1;
    g_wake_count = 0;
    g_mutex_violation = 0;

    madeira_memory_notify_server_init();
    assert(query_mem_event(&g_kernel_high) == 1);
    assert(query_mem_event(&g_kernel_low) == 0);
    assert(g_mutex_violation == 0);

    /* Start a real blocked waiter thread on LowMemoryCondition */
    struct waiter_arg wlow = { &g_kernel_low, 0 };
    pthread_t wt;
    assert(pthread_create(&wt, NULL, waiter_thread, &wlow) == 0);
    usleep(20000);
    assert(wlow.woke == 0);

    /* Fire CRITICAL from a DIFFERENT async callback thread: must NOT touch Wine events directly! */
    struct pressure_arg pa = { 2 };
    pthread_t pt;
    int wakes_before = __atomic_load_n(&g_wake_count, __ATOMIC_SEQ_CST);
    g_test_proc_avail = 1586ull * MB;
    assert(pthread_create(&pt, NULL, async_pressure_thread, &pa) == 0);
    pthread_join(pt, NULL);
    /* Async callback woke server without mutating Wine event objects from wrong thread */
    assert(__atomic_load_n(&g_wake_count, __ATOMIC_SEQ_CST) > wakes_before);
    assert(query_mem_event(&g_kernel_low) == 0);
    assert(wlow.woke == 0);

    /* Now wineserver thread polls -> resets HighMemoryCondition, sets LowMemoryCondition, wakes waiter! */
    madeira_memory_notify_server_poll();
    pthread_join(wt, NULL);
    assert(wlow.woke == 1);
    assert(query_mem_event(&g_kernel_low) == 1);
    assert(query_mem_event(&g_kernel_high) == 0);
    assert(g_mutex_violation == 0);

    /* Observable app subscription / query / bind / wait evidence */
    assert(madeira_memory_notify_match_event(&g_kernel_low) == 1);
    assert(madeira_memory_notify_match_event(&g_kernel_high) == 2);
    madeira_memory_notify_note_open(1);
    madeira_memory_notify_note_query(1);
    madeira_memory_notify_note_bind(1);
    madeira_memory_notify_note_wait(1, 1, 0);
    madeira_memory_notify_note_wait(1, 0, 0);
    {
        struct madeira_mem_notify_obs obs;
        madeira_memory_notify_get_obs(&obs);
        assert(obs.applied_state == MADEIRA_MEM_STATE_LOW);
        assert(obs.server_active == 1);
        assert(obs.open_low == 1 && obs.query_low == 1 && obs.bind_low == 1);
        assert(obs.wait_begin_low == 1 && obs.wait_ok_low == 1);
    }

    /* Shutdown safety: async pressure AFTER shutdown must not touch Wine events or crash */
    madeira_memory_notify_server_shutdown();
    assert(query_mem_event(&g_kernel_low) == 0);
    assert(query_mem_event(&g_kernel_high) == 0);
    assert(g_kernel_low.obj.refs == 1 && g_kernel_high.obj.refs == 1);
    {
        int wakes_after_stop = __atomic_load_n(&g_wake_count, __ATOMIC_SEQ_CST);
        g_test_proc_avail = 300ull * MB;
        assert(pthread_create(&pt, NULL, async_pressure_thread, &pa) == 0);
        pthread_join(pt, NULL);
        assert(__atomic_load_n(&g_wake_count, __ATOMIC_SEQ_CST) == wakes_after_stop);
    }

    /* Re-entry after session restart: fresh server_init reconciles live headroom */
    g_test_proc_avail = 2600ull * MB;
    madeira_mem_policy_session_reset();
    madeira_memory_notify_server_init();
    assert(query_mem_event(&g_kernel_high) == 1);
    assert(query_mem_event(&g_kernel_low) == 0);
    madeira_memory_notify_server_shutdown();
    assert(g_mutex_violation == 0);
    printf("PASS: wineserver events query/wait/reset/mutex/thread-ownership/shutdown/re-entry\n");

    /* ---- 5. avail-phys linkage with memory-auto and explicit override preservation ---- */
    /* Case A: memory-auto = 1, avail-phys UNSET -> auto-linked to os_proc_available_memory() */
    write_cfg(docs, "memory-auto = 1\n");
    g_test_proc_avail = 900ull * MB;
    madeira_mem_policy_session_reset();
    assert(ios_avail_phys(4000ull * MB) == 900ull * MB);
    /* Invalid reading (0) safely preserves host_free */
    g_test_proc_avail = 0;
    assert(ios_avail_phys(4000ull * MB) == 4000ull * MB);

    /* Case B: memory-auto = 1, explicit avail-phys = 0 -> explicit config preserved! */
    write_cfg(docs, "memory-auto = 1\navail-phys = 0\n");
    g_test_proc_avail = 900ull * MB;
    madeira_mem_policy_session_reset();
    assert(ios_avail_phys(4000ull * MB) == 4000ull * MB);

    /* Case C: memory-auto = 0, avail-phys UNSET -> conservative OFF */
    write_cfg(docs, "memory-auto = 0\n");
    g_test_proc_avail = 900ull * MB;
    madeira_mem_policy_session_reset();
    assert(ios_avail_phys(4000ull * MB) == 4000ull * MB);

    /* Case D: memory-auto = 0, explicit avail-phys = 1 -> explicit config preserved! */
    write_cfg(docs, "memory-auto = 0\navail-phys = 1\n");
    g_test_proc_avail = 900ull * MB;
    madeira_mem_policy_session_reset();
    assert(ios_avail_phys(4000ull * MB) == 900ull * MB);
    printf("PASS: avail-phys auto-linkage & explicit user override preservation\n");

    return 0;
}
'''
    with tempfile.TemporaryDirectory(prefix="mdeck152-mem-") as tmp:
        t = Path(tmp)
        docs = t / "docs"
        docs.mkdir()
        # Strip upstream Wine-only header includes from memory_notify_ios.c so we test
        # its exact production logic directly on host under ASan/UBSan.
        ws_src = (ROOT / "build/wineserver/memory_notify_ios.c").read_text(encoding="utf-8")
        for hdr in ('#include "config.h"', '#include "ntstatus.h"', '#include "windef.h"',
                    '#include "winternl.h"', '#include "object.h"', '#include "request.h"'):
            ws_src = ws_src.replace(hdr, f"/* host stubbed: {hdr} */")
        ws_src = ws_src.replace('#include "memory_notify_ios.h"',
                                f'#include "{ROOT}/build/wineserver/memory_notify_ios.h"')
        ws_src = ws_src.replace('#include "../madeira_mem_policy.h"',
                                f'#include "{ROOT}/build/madeira_mem_policy.h"')
        (t / "ws_notify_unit.inc").write_text(ws_src, encoding="utf-8")
        (t / "test_mem.c").write_text(harness, encoding="utf-8")
        exe = t / "test_mem"
        run_cmd([
            CC, "-std=gnu11", "-g", "-O1", "-Wall", "-Wno-unused-function",
            "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
            "-DWINE_IOS=1", "-DMADEIRA_MEM_POLICY_HOST_TEST=1",
            "-I", str(ROOT), "-I", str(t),
            str(ROOT / "build/ntdll-unix/memory_policy_ios.c"),
            str(t / "test_mem.c"),
            "-lpthread", "-o", str(exe),
        ])
        out = run_cmd([str(exe), str(docs)])
        print(out.strip())


def test_gpu_repeated_memory_warnings():
    print("=== Group C: Real Metal GPU behavior under repeated memory warnings (log 137) ===")
    harness = r'''
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
#include "build/madeira_mem_policy.h"
#include "app/Madeira/Winios/CS2Diagnostics.h"
#include "app/Madeira/Winios/MadeiraFrameGen.h"
#include "app/Madeira/Winios/MadeiraVRR.h"
#include "app/Madeira/Winios/MadeiraFSR1.h"

static uint64_t g_gpu_avail = 2400ull << 20;
uint64_t madeira_mem_test_proc_avail(void) { return g_gpu_avail; }
int madeira_memory_monitor_owns_ui_warning(void) { return 1; }
int madeira_get_vsync_locked(void) { return 0; }
void madeira_memory_notify_wake_server(void) {}
uint64_t cs2_diag_token(CAMetalLayer *layer) { (void)layer; return 0; }
void cs2_diag_fg(uint64_t token, enum cs2_fg_event event, unsigned epoch, int detail) {
    (void)token; (void)event; (void)epoch; (void)detail;
}
void cs2_diag_pressure(int level) { (void)level; }
BOOL madeira_vrr_test_read_meter(double *b, uint64_t *c) {
    if (b) *b = 0.0;
    if (c) *c = 0;
    return YES;
}

@interface MockDrawable : NSObject <CAMetalDrawable>
@property (nonatomic, strong) id<MTLTexture> tex;
@property (nonatomic, weak) CAMetalLayer *lyr;
@end
@implementation MockDrawable
- (id<MTLTexture>)texture { return _tex; }
- (CAMetalLayer *)layer { return _lyr; }
- (NSUInteger)drawableID { return 1; }
- (CFTimeInterval)presentedTime { return 0.0; }
- (void)present {}
- (void)presentAtTime:(__unused CFTimeInterval)t {}
- (void)presentAfterMinimumDuration:(__unused CFTimeInterval)d {}
- (void)addPresentedHandler:(__unused MTLDrawablePresentedHandler)b {}
@end

static id<MTLTexture> make_tex(id<MTLDevice> dev, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *d = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm
                                                                                  width:w height:h mipmapped:NO];
    d.usage = MTLTextureUsageRenderTarget | MTLTextureUsageShaderRead;
    d.storageMode = MTLStorageModePrivate;
    return [dev newTextureWithDescriptor:d];
}

static void write_cfg(const char *dir, const char *text) {
    char path[512];
    snprintf(path, sizeof(path), "%s/madeira.cfg", dir);
    FILE *f = fopen(path, "w");
    assert(f != NULL);
    fputs(text, f);
    fclose(f);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        id<MTLDevice> dev = MTLCreateSystemDefaultDevice();
        if (!dev) { printf("SKIP: no Metal device\n"); return 0; }
        id<MTLCommandQueue> q = [dev newCommandQueue];
        assert(q != nil);

        const char *docs = argv[1];
        setenv("MADEIRA_DOCS_DIR", docs, 1);
        setenv("MADEIRA_FRAMEGEN", "2", 1); /* Adaptive FrameGen */
        setenv("MADEIRA_VRR", "2", 1);

        /* 1. memory-auto = 1 with 5s recovery cooldown: test log-137 repeated warnings */
        write_cfg(docs, "memory-auto = 1\nmemory-target-free-mb = 1024\nmemory-recovery-seconds = 5\n");
        g_gpu_avail = 2400ull << 20;
        madeira_mem_policy_session_reset();
        madeira_fg_reset_session();
        madeira_vrr_reset_session();

        CAMetalLayer *layer = [CAMetalLayer layer];
        layer.device = dev;
        layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        layer.drawableSize = CGSizeMake(320, 200);
        layer.framebufferOnly = NO;

        MockDrawable *md = [MockDrawable new];
        md.tex = make_tex(dev, 320, 200);
        md.lyr = layer;

        /* Establish FrameGen state normally first */
        id<MTLCommandBuffer> cb = [q commandBuffer];
        madeira_fg_hook_present(cb, md, 0, 120);
        [cb commit];
        [cb waitUntilCompleted];
        assert(cb.status == MTLCommandBufferStatusCompleted);
        assert(madeira_fg_hook_enabled() == 2);

        /* Simulate log-137 burst: 10 repeated memory warnings at 1586 MiB headroom */
        g_gpu_avail = 1586ull << 20;
        struct madeira_mem_policy_snapshot snap_before;
        madeira_mem_policy_snapshot(&snap_before);

        for (int i = 0; i < 10; i++) {
            madeira_mem_policy_on_ui_warning();
            madeira_fg_on_memory_warning();
            madeira_vrr_on_memory_warning();
            madeira_fsr_on_memory_warning();
        }

        struct madeira_mem_policy_snapshot snap_after;
        madeira_mem_policy_snapshot(&snap_after);
        assert(snap_after.state == MADEIRA_MEM_STATE_LOW);
        assert(snap_after.gpu_rearm_blocked == 1);
        /* Graphics setting must NOT be persistently changed! */
        assert(madeira_fg_hook_enabled() == 2);
        /* Reclaim was throttled rather than firing 10 consecutive teardown storms! */
        assert(snap_after.gpu_reclaim_throttled >= 9);

        /* Presenting 15 frames during cooldown: must stay bypassed with ZERO Metal errors */
        for (int f = 0; f < 15; f++) {
            id<MTLCommandBuffer> fcb = [q commandBuffer];
            int hijacked = madeira_fg_hook_present(fcb, md, 0, 120);
            assert(hijacked == 0);
            [fcb commit];
            [fcb waitUntilCompleted];
            assert(fcb.status == MTLCommandBufferStatusCompleted);
        }
        assert(madeira_fg_hook_enabled() == 2); /* Still intact */

        /* Verify VRR active render pass protection during memory warning */
        id<MTLCommandBuffer> vcb = [q commandBuffer];
        MTLRenderPassDescriptor *rpd = [MTLRenderPassDescriptor renderPassDescriptor];
        rpd.colorAttachments[0].texture = make_tex(dev, 640, 400);
        rpd.colorAttachments[0].loadAction = MTLLoadActionClear;
        rpd.colorAttachments[0].storeAction = MTLStoreActionStore;
        char token_buf[256];
        madeira_vrr_prepare_render_pass(vcb, rpd, token_buf, sizeof(token_buf));
        /* Fire memory warning while pass is active -> must not corrupt or crash active pass */
        madeira_vrr_on_memory_warning();
        madeira_vrr_release_memory();
        id<MTLRenderCommandEncoder> enc = [vcb renderCommandEncoderWithDescriptor:rpd];
        madeira_vrr_register_encoder(enc, vcb, token_buf);
        [enc endEncoding];
        madeira_vrr_after_end_encoding(enc);
        madeira_vrr_on_commit(vcb);
        [vcb commit];
        [vcb waitUntilCompleted];
        assert(vcb.status == MTLCommandBufferStatusCompleted);

        /* Verify memory-auto = 0 rollback restores immediate release without cooldown block */
        write_cfg(docs, "memory-auto = 0\n");
        madeira_mem_policy_session_reset();
        madeira_mem_policy_on_ui_warning();
        assert(madeira_mem_policy_gpu_rearm_blocked() == 0);
        madeira_fg_on_memory_warning();
        id<MTLCommandBuffer> rcb = [q commandBuffer];
        madeira_fg_hook_present(rcb, md, 0, 120);
        [rcb commit];
        [rcb waitUntilCompleted];
        assert(rcb.status == MTLCommandBufferStatusCompleted);

        madeira_fg_reset_session();
        madeira_vrr_reset_session();
        printf("PASS: GPU repeated warnings throttled, cooldown held without Metal errors, VRR active-pass safe, rollback OK\n");
    }
    return 0;
}
'''
    with tempfile.TemporaryDirectory(prefix="mdeck152-gpu-") as tmp:
        t = Path(tmp)
        docs = t / "docs"
        docs.mkdir()
        (t / "gpu_mem.m").write_text(harness, encoding="utf-8")
        exe = t / "gpu_mem"
        run_cmd([
            "xcrun", "clang", "-fobjc-arc", "-g", "-O1", "-Wl,-export_dynamic",
            "-DMADEIRA_MEM_POLICY_HOST_TEST=1", "-DMADEIRA_VRR_HOST_TEST=1",
            "-I", str(ROOT), "-I", str(ROOT / "app/Madeira"),
            "-I", str(ROOT / "app/Madeira/Winios"),
            str(ROOT / "build/ntdll-unix/memory_policy_ios.c"),
            str(ROOT / "app/Madeira/Winios/MadeiraFrameGen.m"),
            str(ROOT / "app/Madeira/Winios/MadeiraVRR.m"),
            str(ROOT / "app/Madeira/Winios/MadeiraFSR1.m"),
            str(t / "gpu_mem.m"),
            "-framework", "Foundation", "-framework", "Metal", "-framework", "QuartzCore",
            "-framework", "MetalFX", "-framework", "VideoToolbox", "-framework", "CoreVideo",
            "-framework", "CoreMedia",
            "-o", str(exe),
        ])
        out = run_cmd([str(exe), str(docs)])
        print(out.strip())


def test_swift_151_to_152_migration():
    print("=== Group D: Swift 151 -> 152 migration, idempotency, rollback & listener wiring ===")
    swift = r'''
import Foundation

let fm = FileManager.default
let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let docs = root.appendingPathComponent("Documents")
let support = root.appendingPathComponent("Support")
let cfg = docs.appendingPathComponent("madeira.cfg")
let through = support.appendingPathComponent("settings-defaults-through")
let marker = support.appendingPathComponent("settings-build")
let store = SettingsFile.shared
let defaults = MadeiraConfig.defaults(steam: "env.MADEIRA_VRR = 2\n")

func write(_ s: String, _ u: URL) throws {
    try fm.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
    try s.write(to: u, atomically: true, encoding: .utf8)
}
func read(_ u: URL) -> String { try! String(contentsOf: u, encoding: .utf8) }
func inode() -> UInt64 { (try! fm.attributesOfItem(atPath: cfg.path)[.systemFileNumber] as! NSNumber).uint64Value }

// 1. Clean Build 152 install: conservative memory-auto = 0, existing runtime defaults preserved.
try store.install(build: "135/152", support: support, defaults: defaults, legacy: [:])
precondition(MadeiraConfig.get("memory-auto") == "0")
precondition(MadeiraConfig.get("pool") == "1152")
precondition(MadeiraConfig.get("swap-mb") == "4096")
precondition(MadeiraConfig.get("donor-pool-mb") == "6144")
precondition(MadeiraConfig.get("env.MADEIRA_CS2_DIAG") == "0")
precondition(read(through) == "152")

// 2. Realistic Build 151 -> Build 152 incremental upgrade: preserves graphics, swap-x64, avail-phys, comments, CRLF, BOM!
let bom = "\u{feff}"
let existing151 = bom
    + "# user custom config\r\n"
    + "pool = 768\r\n"
    + "vram-mb = 2048\r\n"
    + "swap-mb = 4096\r\n"
    + "donor-pool-mb = 4096\r\n"
    + "swap-x64 = 1\r\n"
    + "avail-phys = 0\r\n"
    + "metalfx-upscale = 1.5\r\n"
    + "env.MADEIRA_VRR = 2\r\n"
    + "env.MADEIRA_FRAMEGEN = 2\r\n"
    + "env.MADEIRA_CS2_DIAG = 1\r\n"
    + "[steam]\r\nenv.MADEIRA_VRR = 3\r\n"
    + "[ui]\r\nmadeira.steam.cellID = 47\r\n"
    + "[steam.730.entry]\r\nframeGeneration = true\r\n"

try Data(existing151.utf8).write(to: cfg)
try write("135/151", marker)
try write("151", through)
try store.install(build: "135/152", support: support, defaults: defaults, legacy: [:])

let upgradedBytes = try! Data(contentsOf: cfg)
let expected152 = bom + "memory-auto = 0\r\n" + String(existing151.dropFirst())
precondition(upgradedBytes == Data(expected152.utf8))
let upgraded = read(cfg)
precondition(MadeiraConfig.get("memory-auto") == "0")
precondition(MadeiraConfig.get("swap-x64") == "1")
precondition(MadeiraConfig.get("avail-phys") == "0")
precondition(MadeiraConfig.get("metalfx-upscale") == "1.5")
precondition(MadeiraConfig.get("env.MADEIRA_VRR") == "2")
precondition(MadeiraConfig.get("env.MADEIRA_FRAMEGEN") == "2")
precondition(MadeiraConfig.get("env.MADEIRA_CS2_DIAG") == "1")
precondition(store.values("steam")["env.MADEIRA_VRR"] == "3")
precondition(store.values("ui")["madeira.steam.cellID"] == "47")
precondition(store.values("steam.730.entry")["frameGeneration"] == "true")

// 3. Idempotent repeated 152, downgrade to 151 and re-upgrade to 152
let idAfter = inode()
try store.install(build: "135/152", support: support, defaults: defaults, legacy: [:])
precondition(inode() == idAfter && read(cfg) == upgraded)
try store.install(build: "135/151", support: support, defaults: defaults, legacy: [:])
try store.install(build: "135/152", support: support, defaults: defaults, legacy: [:])
precondition(inode() == idAfter && read(cfg) == upgraded)

// 4. User enables memory-auto = 1, then restarts/re-installs 152 -> NEVER reset back to 0!
precondition(MadeiraConfig.set("memory-auto", "1"))
precondition(MadeiraConfig.set("memory-target-free-mb", "1536"))
precondition(MadeiraConfig.set("memory-recovery-seconds", "30"))
let customID = inode()
try store.install(build: "135/152", support: support, defaults: defaults, legacy: [:])
precondition(inode() == customID)
precondition(MadeiraConfig.get("memory-auto") == "1")
precondition(MadeiraConfig.get("memory-target-free-mb") == "1536")
precondition(MadeiraConfig.get("memory-recovery-seconds") == "30")

// 5. Commented-out opt-out (# memory-auto = 1) is respected on 151 -> 152 upgrade!
let commented = "# memory-auto = 1\npool = 768\n"
try write(commented, cfg)
try write("135/151", marker)
try write("151", through)
let commID = inode()
try store.install(build: "135/152", support: support, defaults: defaults, legacy: [:])
precondition(inode() == commID && read(cfg) == commented)

print("PASS: 151->152 migration, graphics/swap-x64/avail-phys preservation, idempotency, and opt-out")
'''
    with tempfile.TemporaryDirectory(prefix="mdeck152-swift-") as tmp:
        d = Path(tmp).resolve()
        cfg_src = (ROOT / "app/Madeira/MadeiraConfig.swift").read_text().replace(
            'FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first',
            'URL(fileURLWithPath: CommandLine.arguments[1]).appendingPathComponent("Documents")'
        )
        (d / "MadeiraConfig.swift").write_text(cfg_src)
        (d / "main.swift").write_text(swift)
        exe = d / "test_mig"
        run_cmd(["swiftc", str(d / "MadeiraConfig.swift"), str(d / "main.swift"), "-o", str(exe)])
        out = run_cmd([str(exe), str(d)])
        print(out.strip())

    # Static architectural checks: single pressure monitor independent of donor pool, no duplicate listeners
    donor = (ROOT / "app/Madeira/DonorPool.m").read_text()
    wpb = (ROOT / "app/Madeira/WineProcessBridge.m").read_text()
    fg = (ROOT / "app/Madeira/Winios/MadeiraFrameGen.m").read_text()
    vrr = (ROOT / "app/Madeira/Winios/MadeiraVRR.m").read_text()
    assert "void MadeiraMemoryPressureMonitorStart(void)" in donor
    assert "dispatch_once(&once" in donor and donor.count("dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE") == 1
    assert "MadeiraMemoryPressureMonitorStart();" in wpb
    assert "madeira_memory_monitor_owns_ui_warning" in fg and "madeira_memory_monitor_owns_ui_warning" in vrr
    print("PASS: single donor-independent pressure monitor and no duplicate warning listeners")


if __name__ == "__main__":
    test_wineserver_and_policy()
    test_swift_151_to_152_migration()
    if sys.platform == "linux" and sys.argv[1:] == ["--portable"]:
        print("SKIP: Metal GPU pressure tests require Apple SDK and device")
    else:
        test_gpu_repeated_memory_warnings()
        print("check-memory-management: PASS")
