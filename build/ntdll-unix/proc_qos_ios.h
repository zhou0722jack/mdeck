/* GPL-3.0-or-later WITH the Madeira Converter Exception, version 1. */
/* Per-process P-core / E-core QoS scheduling for iOS pseudo-processes. */
#ifndef MADEIRA_PROC_QOS_IOS_H
#define MADEIRA_PROC_QOS_IOS_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* Scheduling modes for manual overrides, rules, and reported effective state. */
#define MADEIRA_PROC_QOS_AUTO       0 /* Automatic (rules + companion auto-E + default P-core) */
#define MADEIRA_PROC_QOS_P_CORE     1 /* QOS_CLASS_USER_INTERACTIVE (performance cores) */
#define MADEIRA_PROC_QOS_E_CORE     2 /* QOS_CLASS_UTILITY (efficiency cores, normal I/O) */
#define MADEIRA_PROC_QOS_BACKGROUND 3 /* QOS_CLASS_BACKGROUND (strict E-core lock, lowest power) */
#define MADEIRA_PROC_QOS_INITIATED  4 /* QOS_CLASS_USER_INITIATED (P-core, below interactive) */

typedef struct MadeiraProcQosInfo {
    uint32_t pid;
    char name[64];
    int32_t thread_count;
    int32_t is_active_game;
    int32_t is_companion;
    int32_t effective_mode; /* MADEIRA_PROC_QOS_P_CORE .. INITIATED */
    int32_t override_mode;  /* MADEIRA_PROC_QOS_AUTO .. BACKGROUND */
    int32_t rule_mode;      /* MADEIRA_PROC_QOS_AUTO (none) or 1..4 */
    uint32_t recent_presents;
} MadeiraProcQosInfo;

/* Lifecycle hooks called from ntdll-unix (loader_ios.c, thread_ios.c, process_ios.c). */
void madeira_proc_qos_register(void *peb, uint32_t pid, const char *image_path_or_name);
void madeira_proc_qos_register_utf16(void *peb, uint32_t pid, const uint16_t *wstr, size_t wchars);
void madeira_proc_qos_unregister(void *peb);
void madeira_proc_qos_thread_enter(void *peb, uint32_t pid, const uint16_t *wstr, size_t wchars);
void madeira_proc_qos_thread_exit(void *peb);

/* Present tracker called from Winios.m (madeira_frame_mark) on D3D9/10/11/12 & OpenGL. */
void madeira_proc_qos_note_present_peb(void *peb, uint32_t width, uint32_t height, uint64_t now_ns);
void madeira_proc_qos_note_present(uint32_t width, uint32_t height);

/* Resolution called from thread_ios.c's madeira_guest_qos_self.
 * Returns a Darwin qos_class_t (or 0 when no process-level override/rule applies).
 * Sets *out_is_override = 1 when the user explicitly overrode this process in-game. */
unsigned int madeira_proc_qos_resolve_for_peb(void *peb, uint64_t now_ns,
                                              int *out_mode, int *out_is_override);

/* Active-game query and CEF memory/crash-loop spawn gate. */
int madeira_proc_qos_has_active_game(void);
void madeira_proc_qos_cef_note_alloc_fail(void *peb, const uint16_t *wstr, size_t wchars,
                                          uint64_t size, unsigned int type, unsigned int status);
void madeira_proc_qos_cef_note_exit(void *peb, const uint16_t *wstr, size_t wchars,
                                    unsigned int exit_code);
int madeira_proc_qos_cef_spawn_blocked(const uint16_t *wstr, size_t wchars, int is_crashpad);
int madeira_proc_qos_cef_retire_for_game(const uint16_t *wstr, size_t wchars, int has_win64_cef_va,
                                         void **out_pebs, int max_pebs, int *out_armed);
int madeira_proc_qos_cef_is_retired_for_game(void);

/* App / SwiftUI public controls. */
int madeira_proc_qos_list(MadeiraProcQosInfo *out, int max_count);
int madeira_proc_qos_set_override(uint32_t pid, int mode);
void madeira_proc_qos_clear_overrides(void);
void madeira_proc_qos_set_auto_companion(int enabled);
int madeira_proc_qos_get_auto_companion(void);
void madeira_proc_qos_reload_rules(void);
void madeira_proc_qos_reset_session(void);

#ifdef PROC_QOS_HOST_TEST
void madeira_proc_qos_set_test_clock(uint64_t (*fn)(void));
void madeira_proc_qos_set_test_current_peb(void *peb);
int madeira_proc_qos_get_eco_gen(void);
#endif

#ifdef __cplusplus
}
#endif

#endif /* MADEIRA_PROC_QOS_IOS_H */
