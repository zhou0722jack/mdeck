/* GPL-3.0-or-later WITH the Madeira Converter Exception, version 1. */
/* Per-process P-core / E-core QoS scheduling for iOS pseudo-processes.
 *
 * All Windows processes inside a Madeira session run as pthread groups within
 * one iOS app process, each identified by its PEB pointer and Windows PID.
 * iOS/XNU does not expose hard physical core pinning, but strictly steers
 * threads between Performance (P) and Efficiency (E) clusters via Darwin QoS:
 *   - USER_INTERACTIVE / USER_INITIATED -> Performance cores
 *   - UTILITY                           -> Efficiency cores (normal I/O)
 *   - BACKGROUND                        -> Strict E-core lock (lowest power)
 *
 * This module provides:
 *   1. Rule-based per-process QoS via MADEIRA_PROCESS_QOS
 *      (e.g. "steamwebhelper.exe=background;steam.exe=utility;explorer.exe=background").
 *   2. Automatic "game on P-cores, companions on E-cores" detection
 *      (MADEIRA_PROC_AUTO_ECO / live toggle): once a non-companion process
 *      actively presents frames (>= 5 frames in 1.5 s at >= 320x200), companion
 *      and background processes drop to E-cores (BACKGROUND for webhelpers,
 *      UTILITY for steam.exe / system services to avoid I/O stalls) and restore
 *      automatically when the game stops presenting for > 3.5 s or exits.
 *   3. Live in-game per-PID manual override API & process snapshot table for
 *      the Session menu's Process Core Scheduler page.
 */

#include "proc_qos_ios.h"

#include <ctype.h>
#include <pthread.h>
#include <pthread/qos.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define PQ_EXPORT __attribute__((visibility("default")))

#define PQ_MAX_PROCS 64
#define PQ_MAX_RULES 32
#define PQ_PRESENT_WINDOW_NS  1500000000ULL /* 1.5 s promotion window */
#define PQ_PRESENT_MIN_FRAMES 5u
#define PQ_ACTIVE_EXPIRE_NS   3500000000ULL /* 3.5 s idle -> restore companions */
#define PQ_FAST_TOUCH_NS       250000000ULL /* 250 ms lock-free fast path */

#define PQ_CEF_MEM_COMMIT         0x1000u
#define PQ_CEF_MEM_RESERVE        0x2000u
#define PQ_CEF_STATUS_NO_MEMORY   0xc0000017u
#define PQ_CEF_STATUS_BREAKPOINT  0x80000003u
#define PQ_CEF_STATUS_FAIL_FAST   0xc0000409u
#define PQ_CEF_STATUS_ACCESS_VIOL 0xc0000005u
#define PQ_CEF_RESERVE_MIN        (4ULL << 30)    /* 4 GiB */
#define PQ_CEF_RESERVE_MAX        (32ULL << 30)   /* 32 GiB */
#define PQ_CEF_MAX_FAILED_PEBS    32
#define PQ_CEF_CRASH_WINDOW_NS    60000000000ULL  /* 60 s rolling crash window */
#define PQ_CEF_CRASH_THRESHOLD    5               /* >=5 distinct-PEB non-OOM crashes in 60 s */
#define PQ_CEF_COOLDOWN_NS        60000000000ULL  /* 60 s cooldown for non-OOM crash loops */
#define PQ_CEF_LOG_THROTTLE_NS    5000000000ULL   /* 5 s spawn-block log throttle */

#ifdef PROC_QOS_HOST_TEST
volatile int ios_eco_gen = 1;
static uint64_t (*pq_test_clock_fn)(void) = NULL;
static void *pq_test_cur_peb = NULL;
void madeira_proc_qos_set_test_clock(uint64_t (*fn)(void)) { pq_test_clock_fn = fn; }
void madeira_proc_qos_set_test_current_peb(void *peb) { pq_test_cur_peb = peb; }
int madeira_proc_qos_get_eco_gen(void) { return __atomic_load_n(&ios_eco_gen, __ATOMIC_ACQUIRE); }
static void *pq_current_peb(void) { return pq_test_cur_peb; }
#else
extern volatile int ios_eco_gen;
extern void *ios_jit_current_peb(void);
static void *pq_current_peb(void) { return ios_jit_current_peb(); }
#endif

static uint64_t pq_now_ns(void)
{
#ifdef PROC_QOS_HOST_TEST
    if (pq_test_clock_fn) return pq_test_clock_fn();
#endif
    return clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
}

static void pq_bump_gen(void)
{
    __atomic_add_fetch(&ios_eco_gen, 1, __ATOMIC_RELEASE);
}

typedef struct {
    char pat[64];
    int mode;
} PQRule;

typedef struct {
    void *peb;              /* NULL = free slot */
    uint32_t pid;
    char name[64];          /* lowercased exe basename */
    int32_t thread_count;
    int32_t is_companion;
    int32_t is_webhelper;
    int32_t rule_mode;      /* 0=none, 1..4 */
    int32_t override_mode;  /* 0=auto, 1..3 */
    uint64_t window_start_ns;
    uint32_t window_count;
    uint64_t last_present_ns;
} PQSlot;

static pthread_mutex_t pq_lock = PTHREAD_MUTEX_INITIALIZER;
static PQSlot pq_slots[PQ_MAX_PROCS];
static PQRule pq_rules[PQ_MAX_RULES];
static int pq_nrules = 0;
static int pq_rules_loaded = 0;

/* Live toggles and lock-free fast-path state. */
static _Atomic int pq_auto_live = -1;       /* -1 = read MADEIRA_PROC_AUTO_ECO env */
static _Atomic int pq_auto_env_cached = -1; /* cached env value for session */
static _Atomic(uintptr_t) pq_active_peb = 0;
static _Atomic uint64_t pq_active_last_ns = 0;
static _Atomic uint32_t pq_active_recent = 0;

/* CEF spawn gate & crash-loop breaker state (pq_lock protects non-atomics). */
typedef struct {
    void *peb;
    uint64_t size;
} PQCefFailedPeb;

static _Atomic int pq_cef_game_gate_cached = -1;
static _Atomic int pq_cef_crash_breaker_cached = -1;
static _Atomic int pq_cef_headless_cached = -1;
static _Atomic int pq_cef_retire_on_game_cached = -1;
static _Atomic int pq_cef_retired_for_game = 0;         /* 1 while a launched game retired Win64 CEF */
static _Atomic int pq_cef_oom_breaker_tripped = 0;      /* permanent for session (4-32 GiB reserve fail + fatal exit) */
static _Atomic uint64_t pq_cef_cooldown_until_ns = 0;   /* non-OOM crash-loop cooldown expiry (0 = inactive) */
static PQCefFailedPeb pq_cef_failed_pebs[PQ_CEF_MAX_FAILED_PEBS];
static int pq_cef_failed_count = 0;
static uint64_t pq_cef_crash_times[PQ_CEF_CRASH_THRESHOLD]; /* rolling distinct-PEB crash timestamps within 60 s */
static int pq_cef_crash_count = 0;
static void *pq_cef_last_crash_peb = NULL;
static uint64_t pq_cef_block_count = 0;
static uint64_t pq_cef_last_log_ns = 0;
static int pq_cef_last_log_reason = 0;

/* Companion/system processes that should never hijack active-game P-core status. */
static const char *const pq_companions[] = {
    "steam.exe",
    "steamwebhelper.exe",
    "steamservice.exe",
    "steamerrorreporter.exe",
    "steamerrorreporter64.exe",
    "steamsysinfo.exe",
    "steamcmd.exe",
    "steammonitor.exe",
    "steamsetup.exe",
    "hardwareupdater.exe",
    "gldriverquery.exe",
    "gldriverquery64.exe",
    "vulkandriverquery.exe",
    "vulkandriverquery64.exe",
    "write_mini_dump.exe",
    "gameoverlayui.exe",
    "gameoverlayui64.exe",
    "fossilize_replay.exe",
    "cefprocess.exe",
    "explorer.exe",
    "services.exe",
    "winedevice.exe",
    "plugplay.exe",
    "svchost.exe",
    "rpcss.exe",
    "conhost.exe",
    "start.exe",
    "wineboot.exe",
    "tabtip.exe",
    "cmd.exe",
    "rundll32.exe",
    "regsvr32.exe",
    "msiexec.exe",
    "wineconsole.exe",
    "crashhandler.exe",
    "crashhandler64.exe",
    "crashpad_handler.exe",
    "unitycrashhandler32.exe",
    "unitycrashhandler64.exe",
    "dxsetup.exe",
    "dxwebsetup.exe",
    "madeira-dock.exe",
    NULL
};

/* Pure browser/overlay helpers safe to lock strictly into QOS_CLASS_BACKGROUND. */
static const char *const pq_webhelpers[] = {
    "steamwebhelper.exe",
    "cefprocess.exe",
    "gameoverlayui.exe",
    "gameoverlayui64.exe",
    "steamerrorreporter.exe",
    "crashhandler.exe",
    "crashhandler64.exe",
    NULL
};

static int pq_name_in_list(const char *lower_name, const char *const *list)
{
    if (!lower_name || !*lower_name) return 0;
    for (int i = 0; list[i]; i++)
        if (strcmp(lower_name, list[i]) == 0) return 1;
    return 0;
}

static unsigned int pq_mode_to_qos(int mode)
{
    switch (mode) {
    case MADEIRA_PROC_QOS_P_CORE:     return QOS_CLASS_USER_INTERACTIVE;
    case MADEIRA_PROC_QOS_E_CORE:     return QOS_CLASS_UTILITY;
    case MADEIRA_PROC_QOS_BACKGROUND: return QOS_CLASS_BACKGROUND;
    case MADEIRA_PROC_QOS_INITIATED:  return QOS_CLASS_USER_INITIATED;
    default:                          return 0;
    }
}

static const char *pq_mode_name(int mode)
{
    switch (mode) {
    case MADEIRA_PROC_QOS_P_CORE:     return "P-core(interactive)";
    case MADEIRA_PROC_QOS_E_CORE:     return "E-core(utility)";
    case MADEIRA_PROC_QOS_BACKGROUND: return "E-core(background)";
    case MADEIRA_PROC_QOS_INITIATED:  return "P-core(initiated)";
    default:                          return "auto";
    }
}

static int pq_parse_mode(const char *s)
{
    char low[32];
    size_t n = 0;
    if (!s) return MADEIRA_PROC_QOS_AUTO;
    while (s[n] && n + 1 < sizeof(low)) {
        low[n] = (char)tolower((unsigned char)s[n]);
        n++;
    }
    low[n] = '\0';
    if (!strcmp(low, "user-interactive") || !strcmp(low, "interactive") ||
        !strcmp(low, "p") || !strcmp(low, "p-core") || !strcmp(low, "pcore") ||
        !strcmp(low, "performance") || !strcmp(low, "high"))
        return MADEIRA_PROC_QOS_P_CORE;
    if (!strcmp(low, "user-initiated") || !strcmp(low, "initiated"))
        return MADEIRA_PROC_QOS_INITIATED;
    if (!strcmp(low, "utility") || !strcmp(low, "e") || !strcmp(low, "e-core") ||
        !strcmp(low, "ecore") || !strcmp(low, "efficiency") || !strcmp(low, "eco"))
        return MADEIRA_PROC_QOS_E_CORE;
    if (!strcmp(low, "background") || !strcmp(low, "bg") || !strcmp(low, "low"))
        return MADEIRA_PROC_QOS_BACKGROUND;
    return MADEIRA_PROC_QOS_AUTO;
}

static int pq_glob_ci(const char *p, const char *s)
{
    for (;;) {
        if (*p == '*') {
            while (*p == '*') p++;
            if (!*p) return 1;
            for (; *s; s++)
                if (pq_glob_ci(p, s)) return 1;
            return 0;
        }
        if (!*p) return !*s;
        if (!*s) return 0;
        if (*p != '?' && tolower((unsigned char)*p) != tolower((unsigned char)*s)) return 0;
        p++;
        s++;
    }
}

static char *pq_trim(char *s, char *end)
{
    while (s < end && (*s == ' ' || *s == '\t')) s++;
    while (end > s && (end[-1] == ' ' || end[-1] == '\t' || end[-1] == '"')) end--;
    if (s < end && *s == '"') s++;
    *end = '\0';
    return s;
}

static void pq_extract_basename_utf8(const char *path, char *out, size_t out_sz)
{
    if (!out || out_sz == 0) return;
    out[0] = '\0';
    if (!path || !*path) return;
    const char *base = path;
    for (const char *p = path; *p; p++)
        if (*p == '\\' || *p == '/') base = p + 1;
    size_t i = 0;
    while (base[i] && i + 1 < out_sz) {
        out[i] = (char)tolower((unsigned char)base[i]);
        i++;
    }
    out[i] = '\0';
}

static void pq_extract_basename_utf16(const uint16_t *wstr, size_t wchars, char *out, size_t out_sz)
{
    if (!out || out_sz == 0) return;
    out[0] = '\0';
    if (!wstr || wchars == 0) return;
    size_t start = 0;
    for (size_t i = 0; i < wchars && wstr[i]; i++) {
        if (wstr[i] == '\\' || wstr[i] == '/') start = i + 1;
    }
    size_t j = 0;
    for (size_t i = start; i < wchars && wstr[i] && j + 1 < out_sz; i++) {
        uint16_t ch = wstr[i];
        out[j++] = (ch < 128) ? (char)tolower((unsigned char)ch) : '?';
    }
    out[j] = '\0';
}

static int pq_match_rules_locked(const char *lower_name)
{
    if (!lower_name || !*lower_name) return MADEIRA_PROC_QOS_AUTO;
    for (int i = 0; i < pq_nrules; i++)
        if (pq_glob_ci(pq_rules[i].pat, lower_name))
            return pq_rules[i].mode;
    return MADEIRA_PROC_QOS_AUTO;
}

static void pq_load_rules_locked(void)
{
    const char *e = getenv("MADEIRA_PROCESS_QOS"); /* Per-process P/E-core QoS rules, e.g. "steamwebhelper.exe=background;steam.exe=utility" */
    pq_nrules = 0;
    pq_rules_loaded = 1;
    if (!e || !*e) return;

    char buf[1024];
    snprintf(buf, sizeof(buf), "%s", e);
    char *next = NULL;
    for (char *p = buf; p && *p && pq_nrules < PQ_MAX_RULES; p = next) {
        char *semi = strchr(p, ';');
        char *end = semi ? semi : p + strlen(p);
        next = semi ? semi + 1 : NULL;
        *end = '\0';
        char *eq = strrchr(p, '=');
        if (!eq) continue;
        char *pat = pq_trim(p, eq);
        char *cls = pq_trim(eq + 1, end);
        if (!*pat || strlen(pat) >= sizeof(pq_rules[0].pat)) continue;
        int mode = pq_parse_mode(cls);
        if (mode == MADEIRA_PROC_QOS_AUTO) {
            dprintf(STDERR_FILENO, "[proc-qos] ignored rule \"%s=%s\": unknown mode\n", pat, cls);
            continue;
        }
        snprintf(pq_rules[pq_nrules].pat, sizeof(pq_rules[pq_nrules].pat), "%s", pat);
        pq_rules[pq_nrules].mode = mode;
        pq_nrules++;
    }
    if (pq_nrules > 0)
        dprintf(STDERR_FILENO, "[proc-qos] MADEIRA_PROCESS_QOS: %d rule(s) active\n", pq_nrules);
}

static int pq_auto_companion_enabled(void)
{
    int live = atomic_load_explicit(&pq_auto_live, memory_order_acquire);
    if (live >= 0) return live;
    int cached = atomic_load_explicit(&pq_auto_env_cached, memory_order_acquire);
    if (cached >= 0) return cached;
    const char *e = getenv("MADEIRA_PROC_AUTO_ECO"); /* 1: keep active rendering game on P-cores and move companion/background Windows processes to E-cores */
    int val = (e && *e && strcmp(e, "0") != 0) ? 1 : 0;
    atomic_store_explicit(&pq_auto_env_cached, val, memory_order_release);
    return val;
}

static int pq_cef_headless_enabled(void)
{
    int cached = atomic_load_explicit(&pq_cef_headless_cached, memory_order_acquire);
    if (cached >= 0) return cached;
    const char *e = getenv("MADEIRA_CEF_HEADLESS"); /* 1: block steamwebhelper.exe from t=0 on silent Win64 Steam -applaunch runs so 64-bit games keep ~37 GB of VA space (0 disables) */
    int val = (e && *e && strcmp(e, "0") != 0) ? 1 : 0;
    atomic_store_explicit(&pq_cef_headless_cached, val, memory_order_release);
    return val;
}

static int pq_cef_game_gate_enabled(void)
{
    int cached = atomic_load_explicit(&pq_cef_game_gate_cached, memory_order_acquire);
    if (cached >= 0) return cached;
    const char *e = getenv("MADEIRA_CEF_GAME_GATE"); /* Default 1: block new steamwebhelper.exe respawns while a game is actively rendering frames (0 disables) */
    int val = (e && strcmp(e, "0") == 0) ? 0 : 1;
    atomic_store_explicit(&pq_cef_game_gate_cached, val, memory_order_release);
    return val;
}

static int pq_cef_retire_on_game_enabled(void)
{
    int cached = atomic_load_explicit(&pq_cef_retire_on_game_cached, memory_order_acquire);
    if (cached >= 0) return cached;
    const char *e = getenv("MADEIRA_CEF_RETIRE_ON_GAME"); /* Default 1: retire Win64 steamwebhelper.exe and reclaim its ~28 GB VA when a game launches (0 disables) */
    int val = (e && strcmp(e, "0") == 0) ? 0 : 1;
    atomic_store_explicit(&pq_cef_retire_on_game_cached, val, memory_order_release);
    return val;
}

static int pq_is_game_launch_candidate(const char *lower)
{
    if (!lower || !*lower) return 0;
    if (pq_name_in_list(lower, pq_companions)) return 0;
    /* Skip common Steam first-time redistributables and Windows CLI helpers so
     * steamwebhelper.exe stays alive until the actual game executable starts. */
    static const char *const non_game_prefixes[] = {
        "vcredist",
        "vc_redist",
        "dotnet",
        "ndp3",
        "ndp4",
        "ue4prereq",
        "ueprereq",
        "directx",
        "physx-",
        "oalinst",
        "powershell",
        "wscript",
        "cscript",
        "taskkill",
        "icacls",
        "robocopy",
        "xcopy",
        "certutil",
        "bcdedit",
        "findstr",
        NULL
    };
    for (int i = 0; non_game_prefixes[i]; i++) {
        size_t len = strlen(non_game_prefixes[i]);
        if (strncmp(lower, non_game_prefixes[i], len) == 0) return 0;
    }
    if (!strcmp(lower, "net.exe") || !strcmp(lower, "sc.exe") ||
        !strcmp(lower, "attrib.exe") || !strcmp(lower, "where.exe"))
        return 0;
    return 1;
}

static int pq_cef_crash_breaker_enabled(void)
{
    int cached = atomic_load_explicit(&pq_cef_crash_breaker_cached, memory_order_acquire);
    if (cached >= 0) return cached;
    const char *e = getenv("MADEIRA_CEF_CRASH_BREAKER"); /* Default 1: stop steamwebhelper.exe crash-respawn loops for the session after a 4-32 GiB reserve failure or repeated abnormal exits (0 disables) */
    int val = (e && strcmp(e, "0") == 0) ? 0 : 1;
    atomic_store_explicit(&pq_cef_crash_breaker_cached, val, memory_order_release);
    return val;
}

static int pq_is_steamwebhelper_utf16(const uint16_t *wstr, size_t wchars)
{
    char lower[64];
    pq_extract_basename_utf16(wstr, wchars, lower, sizeof(lower));
    return strcmp(lower, "steamwebhelper.exe") == 0;
}

static int pq_cef_pop_failed_peb_locked(void *peb, uint64_t *out_size)
{
    if (!peb) return 0;
    for (int i = 0; i < pq_cef_failed_count; i++) {
        if (pq_cef_failed_pebs[i].peb == peb) {
            if (out_size) *out_size = pq_cef_failed_pebs[i].size;
            pq_cef_failed_count--;
            pq_cef_failed_pebs[i] = pq_cef_failed_pebs[pq_cef_failed_count];
            return 1;
        }
    }
    return 0;
}

static int pq_find_slot_locked(void *peb)
{
    if (!peb) return -1;
    for (int i = 0; i < PQ_MAX_PROCS; i++)
        if (pq_slots[i].peb == peb) return i;
    return -1;
}

static int pq_alloc_slot_locked(void *peb, uint32_t pid, const char *lower_name)
{
    if (!pq_rules_loaded) pq_load_rules_locked();
    int idx = pq_find_slot_locked(peb);
    if (idx < 0) {
        for (int i = 0; i < PQ_MAX_PROCS; i++) {
            if (!pq_slots[i].peb) {
                idx = i;
                break;
            }
        }
        if (idx < 0) return -1;
        memset(&pq_slots[idx], 0, sizeof(pq_slots[idx]));
        pq_slots[idx].peb = peb;
        if (pq_cef_last_crash_peb == peb) pq_cef_last_crash_peb = NULL;
    }
    if (pid) pq_slots[idx].pid = pid;
    if (lower_name && *lower_name) {
        int name_changed = strcmp(pq_slots[idx].name, lower_name) != 0;
        snprintf(pq_slots[idx].name, sizeof(pq_slots[idx].name), "%s", lower_name);
        pq_slots[idx].is_companion = pq_name_in_list(lower_name, pq_companions);
        pq_slots[idx].is_webhelper = pq_name_in_list(lower_name, pq_webhelpers);
        pq_slots[idx].rule_mode = pq_match_rules_locked(lower_name);
        if (name_changed) {
            dprintf(STDERR_FILENO, "[proc-qos] register pid=%04x '%s' (companion=%d rule=%s)\n",
                    pq_slots[idx].pid, pq_slots[idx].name, pq_slots[idx].is_companion,
                    pq_mode_name(pq_slots[idx].rule_mode));
        }
    }
    return idx;
}

static int pq_expire_active_locked(uint64_t now_ns)
{
    uintptr_t active = atomic_load_explicit(&pq_active_peb, memory_order_acquire);
    if (!active) return 0;
    uint64_t last = atomic_load_explicit(&pq_active_last_ns, memory_order_acquire);
    if (now_ns > last && now_ns - last > PQ_ACTIVE_EXPIRE_NS) {
        atomic_store_explicit(&pq_active_peb, 0, memory_order_release);
        atomic_store_explicit(&pq_active_recent, 0, memory_order_release);
        dprintf(STDERR_FILENO, "[proc-qos] active game idle (>3.5 s), restoring companion QoS\n");
        return 1;
    }
    return 0;
}

static int pq_effective_mode_locked(const PQSlot *s, uintptr_t active_peb, int auto_comp, int *out_is_override)
{
    if (out_is_override) *out_is_override = 0;
    if (!s) return MADEIRA_PROC_QOS_P_CORE;
    if (s->override_mode != MADEIRA_PROC_QOS_AUTO) {
        if (out_is_override) *out_is_override = 1;
        return s->override_mode;
    }
    if (s->rule_mode != MADEIRA_PROC_QOS_AUTO)
        return s->rule_mode;
    if (auto_comp && active_peb && (uintptr_t)s->peb != active_peb)
        return s->is_webhelper ? MADEIRA_PROC_QOS_BACKGROUND : MADEIRA_PROC_QOS_E_CORE;
    return MADEIRA_PROC_QOS_P_CORE;
}

PQ_EXPORT void madeira_proc_qos_register(void *peb, uint32_t pid, const char *image_path_or_name)
{
    if (!peb) return;
    char lower[64];
    pq_extract_basename_utf8(image_path_or_name, lower, sizeof(lower));
    pthread_mutex_lock(&pq_lock);
    int idx = pq_alloc_slot_locked(peb, pid, lower);
    int need_bump = idx >= 0 && (pq_slots[idx].rule_mode != MADEIRA_PROC_QOS_AUTO ||
                                 (pq_auto_companion_enabled() && atomic_load_explicit(&pq_active_peb, memory_order_acquire)));
    pthread_mutex_unlock(&pq_lock);
    if (need_bump) pq_bump_gen();
}

PQ_EXPORT void madeira_proc_qos_register_utf16(void *peb, uint32_t pid, const uint16_t *wstr, size_t wchars)
{
    if (!peb) return;
    char lower[64];
    pq_extract_basename_utf16(wstr, wchars, lower, sizeof(lower));
    pthread_mutex_lock(&pq_lock);
    int idx = pq_alloc_slot_locked(peb, pid, lower);
    int need_bump = idx >= 0 && (pq_slots[idx].rule_mode != MADEIRA_PROC_QOS_AUTO ||
                                 (pq_auto_companion_enabled() && atomic_load_explicit(&pq_active_peb, memory_order_acquire)));
    pthread_mutex_unlock(&pq_lock);
    if (need_bump) pq_bump_gen();
}

PQ_EXPORT void madeira_proc_qos_unregister(void *peb)
{
    if (!peb) return;
    int bump = 0;
    int cleared_retired = 0;
    char exited_name[64] = "";
    pthread_mutex_lock(&pq_lock);
    int idx = pq_find_slot_locked(peb);
    pq_cef_pop_failed_peb_locked(peb, NULL);
    if (idx >= 0) {
        int was_game = !pq_slots[idx].is_companion;
        snprintf(exited_name, sizeof(exited_name), "%s", pq_slots[idx].name);
        if (atomic_load_explicit(&pq_active_peb, memory_order_acquire) == (uintptr_t)peb) {
            atomic_store_explicit(&pq_active_peb, 0, memory_order_release);
            atomic_store_explicit(&pq_active_recent, 0, memory_order_release);
            dprintf(STDERR_FILENO, "[proc-qos] active game pid=%04x '%s' exited, restoring companion QoS\n",
                    pq_slots[idx].pid, pq_slots[idx].name);
            bump = 1;
        }
        memset(&pq_slots[idx], 0, sizeof(pq_slots[idx]));
        if (was_game && atomic_load_explicit(&pq_cef_retired_for_game, memory_order_acquire)) {
            int other_game = 0;
            for (int i = 0; i < PQ_MAX_PROCS; i++) {
                if (pq_slots[i].peb && !pq_slots[i].is_companion) {
                    other_game = 1;
                    break;
                }
            }
            if (!other_game) {
                atomic_store_explicit(&pq_cef_retired_for_game, 0, memory_order_release);
                cleared_retired = 1;
            }
        }
    }
    pthread_mutex_unlock(&pq_lock);
    if (cleared_retired) {
        dprintf(STDERR_FILENO, "[cef-mem-gate] game '%s' exited; clearing game-launch CEF retirement gate\n",
                exited_name[0] ? exited_name : "process");
    }
    if (bump) pq_bump_gen();
}

PQ_EXPORT void madeira_proc_qos_thread_enter(void *peb, uint32_t pid, const uint16_t *wstr, size_t wchars)
{
    if (!peb) return;
    char lower[64] = "";
    if (wstr && wchars) pq_extract_basename_utf16(wstr, wchars, lower, sizeof(lower));
    pthread_mutex_lock(&pq_lock);
    int idx = pq_alloc_slot_locked(peb, pid, lower[0] ? lower : NULL);
    if (idx >= 0) pq_slots[idx].thread_count++;
    pthread_mutex_unlock(&pq_lock);
}

PQ_EXPORT void madeira_proc_qos_thread_exit(void *peb)
{
    if (!peb) return;
    pthread_mutex_lock(&pq_lock);
    int idx = pq_find_slot_locked(peb);
    if (idx >= 0 && pq_slots[idx].thread_count > 0)
        pq_slots[idx].thread_count--;
    pthread_mutex_unlock(&pq_lock);
}

PQ_EXPORT void madeira_proc_qos_note_present_peb(void *peb, uint32_t width, uint32_t height, uint64_t now_ns)
{
    if (!peb) return;
    /* Ignore tiny helper/tray layers (allow 0x0 when layer size is unknown). */
    if ((width > 0 && width < 320) || (height > 0 && height < 200)) return;

    uintptr_t active = atomic_load_explicit(&pq_active_peb, memory_order_acquire);
    uint64_t active_last = atomic_load_explicit(&pq_active_last_ns, memory_order_relaxed);
    if (active == (uintptr_t)peb && now_ns >= active_last && now_ns - active_last < PQ_FAST_TOUCH_NS) {
        atomic_fetch_add_explicit(&pq_active_recent, 1, memory_order_relaxed);
        return;
    }

    int bump = 0;
    pthread_mutex_lock(&pq_lock);
    if (pq_expire_active_locked(now_ns)) bump = 1;
    int idx = pq_find_slot_locked(peb);
    if (idx >= 0) {
        PQSlot *s = &pq_slots[idx];
        s->last_present_ns = now_ns;
        if (!s->window_start_ns || now_ns < s->window_start_ns ||
            now_ns - s->window_start_ns > PQ_PRESENT_WINDOW_NS) {
            s->window_start_ns = now_ns;
            s->window_count = 1;
        } else {
            s->window_count++;
        }

        uintptr_t cur_active = atomic_load_explicit(&pq_active_peb, memory_order_acquire);
        if (cur_active == (uintptr_t)peb) {
            atomic_store_explicit(&pq_active_last_ns, now_ns, memory_order_release);
            atomic_store_explicit(&pq_active_recent, s->window_count, memory_order_relaxed);
        } else if (!s->is_companion && s->window_count >= PQ_PRESENT_MIN_FRAMES) {
            uint64_t cur_last = atomic_load_explicit(&pq_active_last_ns, memory_order_acquire);
            if (!cur_active || (now_ns > cur_last && now_ns - cur_last > PQ_PRESENT_WINDOW_NS)) {
                atomic_store_explicit(&pq_active_peb, (uintptr_t)peb, memory_order_release);
                atomic_store_explicit(&pq_active_last_ns, now_ns, memory_order_release);
                atomic_store_explicit(&pq_active_recent, s->window_count, memory_order_relaxed);
                dprintf(STDERR_FILENO, "[proc-qos] active game -> pid=%04x '%s' (%ux%u, auto_companion=%d)\n",
                        s->pid, s->name, width, height, pq_auto_companion_enabled());
                if (pq_auto_companion_enabled()) bump = 1;
            }
        }
    }
    pthread_mutex_unlock(&pq_lock);
    if (bump) pq_bump_gen();
}

PQ_EXPORT void madeira_proc_qos_note_present(uint32_t width, uint32_t height)
{
    void *peb = pq_current_peb();
    if (!peb) return;
    madeira_proc_qos_note_present_peb(peb, width, height, pq_now_ns());
}

PQ_EXPORT unsigned int madeira_proc_qos_resolve_for_peb(void *peb, uint64_t now_ns,
                                                        int *out_mode, int *out_is_override)
{
    if (out_mode) *out_mode = MADEIRA_PROC_QOS_AUTO;
    if (out_is_override) *out_is_override = 0;
    if (!peb) return 0;

    int bump = 0;
    int mode = MADEIRA_PROC_QOS_AUTO;
    int is_ov = 0;
    int auto_comp = pq_auto_companion_enabled();

    pthread_mutex_lock(&pq_lock);
    if (!pq_rules_loaded) pq_load_rules_locked();
    if (pq_expire_active_locked(now_ns)) bump = 1;
    int idx = pq_find_slot_locked(peb);
    if (idx >= 0) {
        PQSlot *s = &pq_slots[idx];
        uintptr_t active = atomic_load_explicit(&pq_active_peb, memory_order_acquire);
        if (s->override_mode != MADEIRA_PROC_QOS_AUTO) {
            mode = s->override_mode;
            is_ov = 1;
        } else if (s->rule_mode != MADEIRA_PROC_QOS_AUTO) {
            mode = s->rule_mode;
        } else if (auto_comp && active && (uintptr_t)s->peb != active) {
            mode = s->is_webhelper ? MADEIRA_PROC_QOS_BACKGROUND : MADEIRA_PROC_QOS_E_CORE;
        }
    }
    pthread_mutex_unlock(&pq_lock);

    if (bump) pq_bump_gen();
    if (out_mode) *out_mode = mode;
    if (out_is_override) *out_is_override = is_ov;
    return pq_mode_to_qos(mode);
}

PQ_EXPORT int madeira_proc_qos_has_active_game(void)
{
    uintptr_t active = atomic_load_explicit(&pq_active_peb, memory_order_acquire);
    if (!active) return 0;
    uint64_t now_ns = pq_now_ns();
    uint64_t last = atomic_load_explicit(&pq_active_last_ns, memory_order_acquire);
    if (now_ns > last && now_ns - last > PQ_ACTIVE_EXPIRE_NS) {
        int expired = 0;
        pthread_mutex_lock(&pq_lock);
        expired = pq_expire_active_locked(now_ns);
        active = atomic_load_explicit(&pq_active_peb, memory_order_acquire);
        pthread_mutex_unlock(&pq_lock);
        if (expired) pq_bump_gen();
    }
    return active != 0;
}

PQ_EXPORT void madeira_proc_qos_cef_note_alloc_fail(void *peb, const uint16_t *wstr, size_t wchars,
                                                    uint64_t size, unsigned int type, unsigned int status)
{
    if (!peb) return;
    if (status != PQ_CEF_STATUS_NO_MEMORY) return;
    if (!(type & PQ_CEF_MEM_RESERVE) || (type & PQ_CEF_MEM_COMMIT)) return;
    if (size < PQ_CEF_RESERVE_MIN || size > PQ_CEF_RESERVE_MAX) return;
    if (!pq_cef_crash_breaker_enabled()) return;
    if (!pq_is_steamwebhelper_utf16(wstr, wchars)) return;

    pthread_mutex_lock(&pq_lock);
    int found = -1;
    for (int i = 0; i < pq_cef_failed_count; i++) {
        if (pq_cef_failed_pebs[i].peb == peb) {
            found = i;
            break;
        }
    }
    if (found >= 0) {
        if (size > pq_cef_failed_pebs[found].size)
            pq_cef_failed_pebs[found].size = size;
    } else {
        if (pq_cef_failed_count >= PQ_CEF_MAX_FAILED_PEBS) {
            memmove(&pq_cef_failed_pebs[0], &pq_cef_failed_pebs[1],
                    sizeof(pq_cef_failed_pebs[0]) * (PQ_CEF_MAX_FAILED_PEBS - 1));
            pq_cef_failed_count = PQ_CEF_MAX_FAILED_PEBS - 1;
        }
        pq_cef_failed_pebs[pq_cef_failed_count].peb = peb;
        pq_cef_failed_pebs[pq_cef_failed_count].size = size;
        pq_cef_failed_count++;
    }
    pthread_mutex_unlock(&pq_lock);
}

PQ_EXPORT void madeira_proc_qos_cef_note_exit(void *peb, const uint16_t *wstr, size_t wchars,
                                              unsigned int exit_code)
{
    int is_webhelper = pq_is_steamwebhelper_utf16(wstr, wchars);
    if (!is_webhelper && !peb) return;

    int had_reserve_fail = 0;
    uint64_t failed_size = 0;
    int newly_tripped_oom = 0;
    int newly_tripped_cooldown = 0;
    uint64_t now_ns = (is_webhelper && exit_code != 0) ? pq_now_ns() : 0;

    pthread_mutex_lock(&pq_lock);
    had_reserve_fail = pq_cef_pop_failed_peb_locked(peb, &failed_size);
    if (exit_code == 0) {
        if (peb && pq_cef_last_crash_peb == peb)
            pq_cef_last_crash_peb = NULL;
    } else if (is_webhelper && pq_cef_crash_breaker_enabled()) {
        int is_fatal_reserve_exit = (exit_code == PQ_CEF_STATUS_BREAKPOINT ||
                                     exit_code == PQ_CEF_STATUS_NO_MEMORY ||
                                     exit_code == PQ_CEF_STATUS_FAIL_FAST ||
                                     exit_code == PQ_CEF_STATUS_ACCESS_VIOL);
        int dup_same_peb = (peb && pq_cef_last_crash_peb == peb);
        int oom_already = atomic_load_explicit(&pq_cef_oom_breaker_tripped, memory_order_relaxed);

        if (had_reserve_fail && is_fatal_reserve_exit && !oom_already) {
            atomic_store_explicit(&pq_cef_oom_breaker_tripped, 1, memory_order_release);
            newly_tripped_oom = 1;
            oom_already = 1;
        }

        if (!dup_same_peb) {
            pq_cef_last_crash_peb = peb;
            if (!oom_already) {
                uint64_t cooldown_until = atomic_load_explicit(&pq_cef_cooldown_until_ns, memory_order_relaxed);
                if (cooldown_until && now_ns >= cooldown_until) {
                    atomic_store_explicit(&pq_cef_cooldown_until_ns, 0, memory_order_release);
                    cooldown_until = 0;
                }
                if (!cooldown_until) {
                    int keep = 0;
                    for (int i = 0; i < pq_cef_crash_count; i++) {
                        if (now_ns >= pq_cef_crash_times[i] &&
                            now_ns - pq_cef_crash_times[i] <= PQ_CEF_CRASH_WINDOW_NS) {
                            pq_cef_crash_times[keep++] = pq_cef_crash_times[i];
                        }
                    }
                    pq_cef_crash_count = keep;
                    if (pq_cef_crash_count < PQ_CEF_CRASH_THRESHOLD)
                        pq_cef_crash_times[pq_cef_crash_count++] = now_ns;
                    if (pq_cef_crash_count >= PQ_CEF_CRASH_THRESHOLD) {
                        uint64_t until = (UINT64_MAX - now_ns < PQ_CEF_COOLDOWN_NS)
                                             ? UINT64_MAX
                                             : (now_ns + PQ_CEF_COOLDOWN_NS);
                        atomic_store_explicit(&pq_cef_cooldown_until_ns, until, memory_order_release);
                        pq_cef_crash_count = 0;
                        newly_tripped_cooldown = 1;
                    }
                }
            }
        }
    }
    pthread_mutex_unlock(&pq_lock);

    if (newly_tripped_oom) {
        dprintf(STDERR_FILENO,
                "[cef-mem-gate] steamwebhelper.exe exited 0x%08x after failed %llu MiB reserve; "
                "tripping session crash breaker (MADEIRA_CEF_CRASH_BREAKER=0 to disable)\n",
                exit_code, (unsigned long long)(failed_size >> 20));
    } else if (newly_tripped_cooldown) {
        dprintf(STDERR_FILENO,
                "[cef-mem-gate] steamwebhelper.exe exited abnormally 0x%08x (>=%d crashes in 60 s); "
                "entering 60 s cooldown (MADEIRA_CEF_CRASH_BREAKER=0 to disable)\n",
                exit_code, PQ_CEF_CRASH_THRESHOLD);
    }
}

PQ_EXPORT int madeira_proc_qos_cef_spawn_blocked(const uint16_t *wstr, size_t wchars, int is_crashpad)
{
    if (is_crashpad) return 0;
    if (!pq_is_steamwebhelper_utf16(wstr, wchars)) return 0;

    int reason_headless = pq_cef_headless_enabled();
    int breaker_on = pq_cef_crash_breaker_enabled();
    int reason_oom = !reason_headless && breaker_on &&
                     atomic_load_explicit(&pq_cef_oom_breaker_tripped, memory_order_acquire);
    int reason_cooldown = 0;
    uint64_t now_ns = 0;

    if (!reason_headless && !reason_oom && breaker_on) {
        uint64_t cooldown_until = atomic_load_explicit(&pq_cef_cooldown_until_ns, memory_order_acquire);
        if (cooldown_until) {
            now_ns = pq_now_ns();
            if (now_ns < cooldown_until) {
                reason_cooldown = 1;
            } else {
                int cleared = 0;
                pthread_mutex_lock(&pq_lock);
                uint64_t cur_until = atomic_load_explicit(&pq_cef_cooldown_until_ns, memory_order_relaxed);
                if (cur_until && now_ns >= cur_until) {
                    atomic_store_explicit(&pq_cef_cooldown_until_ns, 0, memory_order_release);
                    cleared = 1;
                } else if (cur_until && now_ns < cur_until) {
                    reason_cooldown = 1;
                }
                pthread_mutex_unlock(&pq_lock);
                if (cleared) {
                    dprintf(STDERR_FILENO,
                            "[cef-mem-gate] steamwebhelper.exe crash-loop cooldown expired; allowing retry\n");
                }
            }
        }
    }

    int reason_retired = !reason_headless && !reason_oom && !reason_cooldown && pq_cef_game_gate_enabled() &&
                         pq_cef_retire_on_game_enabled() &&
                         atomic_load_explicit(&pq_cef_retired_for_game, memory_order_acquire);
    int reason_game = !reason_headless && !reason_oom && !reason_cooldown && !reason_retired &&
                      pq_cef_game_gate_enabled() && madeira_proc_qos_has_active_game();
    if (!reason_headless && !reason_oom && !reason_cooldown && !reason_retired && !reason_game) return 0;

    int cur_reason = reason_headless ? 4 : (reason_oom ? 1 : (reason_cooldown ? 2 : (reason_retired ? 5 : 3)));
    const char *reason_str = reason_headless ? "headless Steam -applaunch"
                             : (reason_oom ? "crash-loop breaker active"
                             : (reason_cooldown ? "crash-loop cooldown active"
                             : (reason_retired ? "retired for game launch"
                                               : "active game rendering")));
    int should_log = 0;
    uint64_t count = 0;
    if (!now_ns) now_ns = pq_now_ns();

    pthread_mutex_lock(&pq_lock);
    pq_cef_block_count++;
    count = pq_cef_block_count;
    if (!pq_cef_last_log_ns || pq_cef_last_log_reason != cur_reason ||
        (now_ns >= pq_cef_last_log_ns && now_ns - pq_cef_last_log_ns >= PQ_CEF_LOG_THROTTLE_NS)) {
        pq_cef_last_log_ns = now_ns ? now_ns : 1;
        pq_cef_last_log_reason = cur_reason;
        should_log = 1;
    }
    pthread_mutex_unlock(&pq_lock);

    if (should_log) {
        dprintf(STDERR_FILENO, "[cef-mem-gate] blocking steamwebhelper.exe spawn (%s, hits=%llu)\n",
                reason_str, (unsigned long long)count);
    }
    return 1;
}

PQ_EXPORT int madeira_proc_qos_cef_retire_for_game(const uint16_t *wstr, size_t wchars, int has_win64_cef_va,
                                                   void **out_pebs, int max_pebs, int *out_armed)
{
    if (out_armed) *out_armed = 0;
    if (!has_win64_cef_va) return 0;
    if (!pq_cef_retire_on_game_enabled()) return 0;

    char lower[64];
    pq_extract_basename_utf16(wstr, wchars, lower, sizeof(lower));
    if (!pq_is_game_launch_candidate(lower)) return 0;

    int found = 0;
    pthread_mutex_lock(&pq_lock);
    for (int i = 0; i < PQ_MAX_PROCS; i++) {
        if (pq_slots[i].peb && strcmp(pq_slots[i].name, "steamwebhelper.exe") == 0) {
            if (out_pebs && found < max_pebs)
                out_pebs[found] = pq_slots[i].peb;
            found++;
        }
    }
    atomic_store_explicit(&pq_cef_retired_for_game, 1, memory_order_release);
    pthread_mutex_unlock(&pq_lock);

    if (out_armed) *out_armed = 1;
    return found > max_pebs && out_pebs ? max_pebs : found;
}

PQ_EXPORT int madeira_proc_qos_cef_is_retired_for_game(void)
{
    return atomic_load_explicit(&pq_cef_retired_for_game, memory_order_acquire) != 0;
}

PQ_EXPORT int madeira_proc_qos_list(MadeiraProcQosInfo *out, int max_count)
{
    if (!out || max_count <= 0) return 0;
    uint64_t now_ns = pq_now_ns();
    int auto_comp = pq_auto_companion_enabled();
    int bump = 0;
    int count = 0;

    pthread_mutex_lock(&pq_lock);
    if (!pq_rules_loaded) pq_load_rules_locked();
    if (pq_expire_active_locked(now_ns)) bump = 1;
    uintptr_t active = atomic_load_explicit(&pq_active_peb, memory_order_acquire);
    uint32_t active_rec = atomic_load_explicit(&pq_active_recent, memory_order_relaxed);
    for (int i = 0; i < PQ_MAX_PROCS && count < max_count; i++) {
        PQSlot *s = &pq_slots[i];
        if (!s->peb) continue;
        MadeiraProcQosInfo *dst = &out[count++];
        memset(dst, 0, sizeof(*dst));
        dst->pid = s->pid;
        snprintf(dst->name, sizeof(dst->name), "%s", s->name[0] ? s->name : "process");
        dst->thread_count = s->thread_count;
        dst->is_active_game = ((uintptr_t)s->peb == active) ? 1 : 0;
        dst->is_companion = s->is_companion;
        dst->override_mode = s->override_mode;
        dst->rule_mode = s->rule_mode;
        dst->effective_mode = pq_effective_mode_locked(s, active, auto_comp, NULL);
        if (dst->is_active_game) {
            dst->recent_presents = active_rec > s->window_count ? active_rec : s->window_count;
        } else if (s->last_present_ns && now_ns >= s->last_present_ns &&
                   now_ns - s->last_present_ns <= PQ_PRESENT_WINDOW_NS) {
            dst->recent_presents = s->window_count;
        }
    }
    pthread_mutex_unlock(&pq_lock);

    if (bump) pq_bump_gen();
    return count;
}

PQ_EXPORT int madeira_proc_qos_set_override(uint32_t pid, int mode)
{
    if (!pid || mode < MADEIRA_PROC_QOS_AUTO || mode > MADEIRA_PROC_QOS_BACKGROUND) return 0;
    int found = 0;
    char name[64] = "";
    pthread_mutex_lock(&pq_lock);
    for (int i = 0; i < PQ_MAX_PROCS; i++) {
        if (pq_slots[i].peb && pq_slots[i].pid == pid) {
            pq_slots[i].override_mode = mode;
            snprintf(name, sizeof(name), "%s", pq_slots[i].name);
            found = 1;
            break;
        }
    }
    pthread_mutex_unlock(&pq_lock);
    if (found) {
        dprintf(STDERR_FILENO, "[proc-qos] override pid=%04x '%s' -> %s\n", pid, name, pq_mode_name(mode));
        pq_bump_gen();
    }
    return found;
}

PQ_EXPORT void madeira_proc_qos_clear_overrides(void)
{
    int changed = 0;
    pthread_mutex_lock(&pq_lock);
    for (int i = 0; i < PQ_MAX_PROCS; i++) {
        if (pq_slots[i].peb && pq_slots[i].override_mode != MADEIRA_PROC_QOS_AUTO) {
            pq_slots[i].override_mode = MADEIRA_PROC_QOS_AUTO;
            changed = 1;
        }
    }
    pthread_mutex_unlock(&pq_lock);
    if (changed) {
        dprintf(STDERR_FILENO, "[proc-qos] cleared all manual process overrides\n");
        pq_bump_gen();
    }
}

PQ_EXPORT void madeira_proc_qos_set_auto_companion(int enabled)
{
    int want = enabled < 0 ? -1 : (enabled ? 1 : 0);
    int prev = atomic_exchange_explicit(&pq_auto_live, want, memory_order_acq_rel);
    if (prev != want) {
        dprintf(STDERR_FILENO, "[proc-qos] auto companion E-core -> %s\n",
                want < 0 ? "env" : (want ? "ON" : "OFF"));
        pq_bump_gen();
    }
}

PQ_EXPORT int madeira_proc_qos_get_auto_companion(void)
{
    return pq_auto_companion_enabled();
}

PQ_EXPORT void madeira_proc_qos_reload_rules(void)
{
    pthread_mutex_lock(&pq_lock);
    pq_load_rules_locked();
    atomic_store_explicit(&pq_auto_env_cached, -1, memory_order_release);
    atomic_store_explicit(&pq_cef_game_gate_cached, -1, memory_order_release);
    atomic_store_explicit(&pq_cef_crash_breaker_cached, -1, memory_order_release);
    atomic_store_explicit(&pq_cef_headless_cached, -1, memory_order_release);
    atomic_store_explicit(&pq_cef_retire_on_game_cached, -1, memory_order_release);
    for (int i = 0; i < PQ_MAX_PROCS; i++) {
        if (pq_slots[i].peb && pq_slots[i].name[0])
            pq_slots[i].rule_mode = pq_match_rules_locked(pq_slots[i].name);
    }
    pthread_mutex_unlock(&pq_lock);
    pq_bump_gen();
}

PQ_EXPORT void madeira_proc_qos_reset_session(void)
{
    pthread_mutex_lock(&pq_lock);
    memset(pq_slots, 0, sizeof(pq_slots));
    pq_nrules = 0;
    pq_rules_loaded = 0;
    atomic_store_explicit(&pq_auto_live, -1, memory_order_release);
    atomic_store_explicit(&pq_auto_env_cached, -1, memory_order_release);
    atomic_store_explicit(&pq_active_peb, 0, memory_order_release);
    atomic_store_explicit(&pq_active_last_ns, 0, memory_order_release);
    atomic_store_explicit(&pq_active_recent, 0, memory_order_release);
    atomic_store_explicit(&pq_cef_game_gate_cached, -1, memory_order_release);
    atomic_store_explicit(&pq_cef_crash_breaker_cached, -1, memory_order_release);
    atomic_store_explicit(&pq_cef_headless_cached, -1, memory_order_release);
    atomic_store_explicit(&pq_cef_retire_on_game_cached, -1, memory_order_release);
    atomic_store_explicit(&pq_cef_retired_for_game, 0, memory_order_release);
    atomic_store_explicit(&pq_cef_oom_breaker_tripped, 0, memory_order_release);
    atomic_store_explicit(&pq_cef_cooldown_until_ns, 0, memory_order_release);
    memset(pq_cef_failed_pebs, 0, sizeof(pq_cef_failed_pebs));
    pq_cef_failed_count = 0;
    memset(pq_cef_crash_times, 0, sizeof(pq_cef_crash_times));
    pq_cef_crash_count = 0;
    pq_cef_last_crash_peb = NULL;
    pq_cef_block_count = 0;
    pq_cef_last_log_ns = 0;
    pq_cef_last_log_reason = 0;
    pthread_mutex_unlock(&pq_lock);
    pq_bump_gen();
}
