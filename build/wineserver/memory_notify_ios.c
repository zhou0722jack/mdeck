/*
 * Wineserver-side standard Windows memory resource notifications.
 *
 * Acquires the existing permanent \KernelObjects\LowMemoryCondition and
 * \KernelObjects\HighMemoryCondition events created by directory.c and drives
 * them strictly on the wineserver thread via set_event()/reset_event().
 *
 * Mutual exclusion: transitions ALWAYS reset the previously active event
 * before signaling the newly active event so no observer ever sees both
 * LowMemoryCondition and HighMemoryCondition signaled at the same time.
 */

#include "config.h"

#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "ntstatus.h"
#include "windef.h"
#include "winternl.h"

#include "object.h"
#include "request.h"
#include "memory_notify_ios.h"
#include "../madeira_mem_policy.h"

extern int ios_obj_is_event(struct object *obj);
extern void ios_wineserver_wake(void) __attribute__((weak));

#ifndef MADEIRA_WS_EXPORT
#define MADEIRA_WS_EXPORT __attribute__((visibility("default")))
#endif

#define NS_PER_SEC 1000000000ull

/* Server-thread-owned event handles and state. */
static struct event *g_low_event;
static struct event *g_high_event;
static pthread_t g_server_thread;
static int g_has_server_thread;
static int g_applied_state = -1;
static uint64_t g_last_seen_seq;
static uint64_t g_last_tick_ns;
static uint64_t g_last_log_ns;
static unsigned g_log_lines;
static unsigned long long g_transitions;

/* Observable application query/subscription evidence (server-thread-only). */
static unsigned long long g_open_low, g_open_high;
static unsigned long long g_query_low, g_query_high;
static unsigned long long g_bind_low, g_bind_high;
static unsigned long long g_wait_begin_low, g_wait_begin_high;
static unsigned long long g_wait_ok_low, g_wait_ok_high;
static unsigned long long g_wait_to_low, g_wait_to_high;
static unsigned long long g_last_logged_obs_sum;

/* Cross-thread atomic guard: 1 only between server_init() and server_shutdown(). */
static int g_server_active = 0;

static uint64_t ws_mem_now_ns(void)
{
    struct timespec ts;
#ifdef CLOCK_UPTIME_RAW
    clock_gettime(CLOCK_UPTIME_RAW, &ts);
#else
    clock_gettime(CLOCK_MONOTONIC, &ts);
#endif
    return (uint64_t)ts.tv_sec * NS_PER_SEC + (uint64_t)ts.tv_nsec;
}

static int ws_on_server_thread(void)
{
    return g_has_server_thread && pthread_equal(pthread_self(), g_server_thread);
}

static struct event *ws_open_kernel_event(const char *ascii)
{
    WCHAR buf[64];
    struct unicode_str name;
    struct object *obj;
    unsigned i;

    for (i = 0; ascii[i] && i < 63; i++) buf[i] = (unsigned char)ascii[i];
    name.str = buf;
    name.len = i * sizeof(WCHAR);

    {
        struct object_params params = { 0 };
        params.name = name;
        obj = open_named_object(&params);
    }
    if (!obj) return NULL;
    if (!ios_obj_is_event(obj)) {
        release_object(obj);
        return NULL;
    }
    return (struct event *)obj;
}

static void ws_apply_state_locked(int want_state)
{
    /* Strict reset-before-set guarantees mutual exclusion at every instant. */
    switch (want_state) {
    case MADEIRA_MEM_STATE_LOW:
        if (g_high_event) reset_event(g_high_event);
        if (g_low_event)  set_event(g_low_event);
        break;
    case MADEIRA_MEM_STATE_HIGH:
        if (g_low_event)  reset_event(g_low_event);
        if (g_high_event) set_event(g_high_event);
        break;
    case MADEIRA_MEM_STATE_NEUTRAL:
    default:
        want_state = MADEIRA_MEM_STATE_NEUTRAL;
        if (g_low_event)  reset_event(g_low_event);
        if (g_high_event) reset_event(g_high_event);
        break;
    }
    g_applied_state = want_state;
}

static unsigned long long ws_obs_sum(void)
{
    return g_open_low + g_open_high + g_query_low + g_query_high +
           g_bind_low + g_bind_high + g_wait_begin_low + g_wait_begin_high;
}

static void ws_log_state(const char *tag,
                         int prev_state,
                         int next_state,
                         unsigned int src_mask,
                         uint64_t avail_mb,
                         int avail_valid,
                         int pressure,
                         uint64_t now_ns,
                         int force)
{
    char src_buf[128];
    int low_bit = (next_state == MADEIRA_MEM_STATE_LOW) ? 1 : 0;
    int high_bit = (next_state == MADEIRA_MEM_STATE_HIGH) ? 1 : 0;
    int conflict = (src_mask & MADEIRA_MEM_SRC_CONFLICT) ? 1 : 0;

    if (!force) {
        if (g_log_lines >= 128) return;
        if (g_log_lines >= 16 && now_ns >= g_last_log_ns &&
            (now_ns - g_last_log_ns) < 2ull * NS_PER_SEC)
            return;
    }
    g_last_log_ns = now_ns;
    g_log_lines++;
    g_last_logged_obs_sum = ws_obs_sum();

    madeira_mem_format_source(src_mask, src_buf, sizeof(src_buf));
    fprintf(stderr,
            "[win-mem-notify] %s state=%s->%s low=%d high=%d source=%s pressure=%d "
            "avail_mb=%llu%s conflict=%d transitions=%llu "
            "obs(open=%llu/%llu query=%llu/%llu bind=%llu/%llu wait=%llu/%llu ok=%llu/%llu to=%llu/%llu)\n",
            tag,
            prev_state < 0 ? "INIT" : madeira_mem_state_name(prev_state),
            madeira_mem_state_name(next_state),
            low_bit, high_bit,
            src_buf, pressure,
            (unsigned long long)avail_mb,
            avail_valid ? "" : "(invalid)",
            conflict,
            g_transitions,
            g_open_low, g_open_high,
            g_query_low, g_query_high,
            g_bind_low, g_bind_high,
            g_wait_begin_low, g_wait_begin_high,
            g_wait_ok_low, g_wait_ok_high,
            g_wait_to_low, g_wait_to_high);
}

static void ws_sync_from_policy(int force_apply, const char *tag)
{
    uint64_t seq = 0, avail_mb = 0;
    unsigned int src = 0;
    int avail_valid = 0, pressure = -1;
    int desired;
    int prev = g_applied_state;
    uint64_t now_ns = ws_mem_now_ns();

    desired = madeira_mem_policy_desired_state(&seq, &src, &avail_mb, &avail_valid, &pressure);
    g_last_seen_seq = seq;

    if (force_apply || desired != g_applied_state) {
        ws_apply_state_locked(desired);
        if (prev >= 0 && desired != prev) g_transitions++;
        ws_log_state(tag, prev, desired, src, avail_mb, avail_valid, pressure, now_ns, force_apply);
    } else if (ws_obs_sum() != g_last_logged_obs_sum &&
               now_ns >= g_last_log_ns &&
               (now_ns - g_last_log_ns) >= 30ull * NS_PER_SEC) {
        ws_log_state("obs", prev, desired, src, avail_mb, avail_valid, pressure, now_ns, 0);
    }
}

void madeira_memory_notify_server_init(void)
{
    /* Defensive cleanup if re-entering wineserver_main() after an abnormal exit. */
    if (g_low_event || g_high_event) {
        madeira_memory_notify_server_shutdown();
    }

    g_server_thread = pthread_self();
    g_has_server_thread = 1;
    g_applied_state = -1;
    g_last_seen_seq = 0;
    g_last_tick_ns = ws_mem_now_ns();
    g_last_log_ns = 0;
    g_log_lines = 0;
    g_transitions = 0;
    g_open_low = g_open_high = 0;
    g_query_low = g_query_high = 0;
    g_bind_low = g_bind_high = 0;
    g_wait_begin_low = g_wait_begin_high = 0;
    g_wait_ok_low = g_wait_ok_high = 0;
    g_wait_to_low = g_wait_to_high = 0;
    g_last_logged_obs_sum = 0;

    g_low_event = ws_open_kernel_event("\\KernelObjects\\LowMemoryCondition");
    g_high_event = ws_open_kernel_event("\\KernelObjects\\HighMemoryCondition");
    if (!g_low_event || !g_high_event) {
        fprintf(stderr,
                "[win-mem-notify] init warning: missing kernel events low=%d high=%d\n",
                g_low_event != NULL, g_high_event != NULL);
    }

    /* Evaluate initial policy state before wineserver_ready so first client sees live state. */
    madeira_mem_policy_tick();
    ws_sync_from_policy(1, "init");
    fprintf(stderr,
            "[win-mem-notify] limits: server tracks open/query/inproc-bind/server-wait; "
            "subsequent in-process fastsync/madsync zero-timeout polls do not enter wineserver; "
            "no assumption that games subscribe\n");

    __atomic_store_n(&g_server_active, 1, __ATOMIC_RELEASE);
}

void madeira_memory_notify_server_poll(void)
{
    uint64_t seq = 0, now_ns;
    int desired;

    if (!__atomic_load_n(&g_server_active, __ATOMIC_ACQUIRE)) return;
    if (!ws_on_server_thread()) return;

    /* Fast path: single atomic read unless policy published a change or 1s elapsed. */
    desired = madeira_mem_policy_desired_state(&seq, NULL, NULL, NULL, NULL);
    if (seq != g_last_seen_seq || desired != g_applied_state) {
        ws_sync_from_policy(0, "transition");
        return;
    }

    now_ns = ws_mem_now_ns();
    if (now_ns >= g_last_tick_ns && (now_ns - g_last_tick_ns) >= NS_PER_SEC) {
        g_last_tick_ns = now_ns;
        madeira_mem_policy_tick();
        ws_sync_from_policy(0, "tick");
    }
}

void madeira_memory_notify_server_shutdown(void)
{
    __atomic_store_n(&g_server_active, 0, __ATOMIC_RELEASE);
    if (!ws_on_server_thread()) return;

    if (g_transitions || ws_obs_sum()) {
        uint64_t avail_mb = 0;
        unsigned int src = 0;
        int avail_valid = 0, pressure = -1;
        madeira_mem_policy_desired_state(NULL, &src, &avail_mb, &avail_valid, &pressure);
        ws_log_state("shutdown", g_applied_state, MADEIRA_MEM_STATE_NEUTRAL,
                     src, avail_mb, avail_valid, pressure, ws_mem_now_ns(), 1);
    }

    if (g_low_event) {
        reset_event(g_low_event);
        release_object(g_low_event);
        g_low_event = NULL;
    }
    if (g_high_event) {
        reset_event(g_high_event);
        release_object(g_high_event);
        g_high_event = NULL;
    }
    g_applied_state = -1;
    g_has_server_thread = 0;
}

MADEIRA_WS_EXPORT void madeira_memory_notify_wake_server(void)
{
    /* Cross-thread-safe: NEVER touches Wine objects, only wakes the server loop. */
    if (!__atomic_load_n(&g_server_active, __ATOMIC_ACQUIRE)) return;
    if (ios_wineserver_wake) ios_wineserver_wake();
}

int madeira_memory_notify_match_event(const void *event_obj)
{
    if (!event_obj) return 0;
    if (event_obj == (const void *)g_low_event) return 1;
    if (event_obj == (const void *)g_high_event) return 2;
    return 0;
}

void madeira_memory_notify_note_open(int which)
{
    if (!ws_on_server_thread()) return;
    if (which == 1) {
        g_open_low++;
        if (g_open_low <= 4)
            fprintf(stderr, "[win-mem-notify] app-subscribe event=LowMemoryCondition count=%llu state=%s\n",
                    g_open_low, madeira_mem_state_name(g_applied_state));
    } else if (which == 2) {
        g_open_high++;
        if (g_open_high <= 4)
            fprintf(stderr, "[win-mem-notify] app-subscribe event=HighMemoryCondition count=%llu state=%s\n",
                    g_open_high, madeira_mem_state_name(g_applied_state));
    }
}

void madeira_memory_notify_note_query(int which)
{
    if (!ws_on_server_thread()) return;
    if (which == 1) g_query_low++;
    else if (which == 2) g_query_high++;
}

void madeira_memory_notify_note_bind(int which)
{
    if (!ws_on_server_thread()) return;
    if (which == 1) g_bind_low++;
    else if (which == 2) g_bind_high++;
}

void madeira_memory_notify_note_wait(int which, int begin, unsigned int status)
{
    if (!ws_on_server_thread()) return;
    if (which == 1) {
        if (begin) g_wait_begin_low++;
        else if (status == STATUS_TIMEOUT) g_wait_to_low++;
        else g_wait_ok_low++;
    } else if (which == 2) {
        if (begin) g_wait_begin_high++;
        else if (status == STATUS_TIMEOUT) g_wait_to_high++;
        else g_wait_ok_high++;
    }
}

void madeira_memory_notify_get_obs(struct madeira_mem_notify_obs *out)
{
    if (!out) return;
    memset(out, 0, sizeof(*out));
    out->applied_state = g_applied_state;
    out->server_active = __atomic_load_n(&g_server_active, __ATOMIC_ACQUIRE);
    out->transitions = g_transitions;
    out->open_low = g_open_low;
    out->open_high = g_open_high;
    out->query_low = g_query_low;
    out->query_high = g_query_high;
    out->bind_low = g_bind_low;
    out->bind_high = g_bind_high;
    out->wait_begin_low = g_wait_begin_low;
    out->wait_begin_high = g_wait_begin_high;
    out->wait_ok_low = g_wait_ok_low;
    out->wait_ok_high = g_wait_ok_high;
    out->wait_to_low = g_wait_to_low;
    out->wait_to_high = g_wait_to_high;
}
