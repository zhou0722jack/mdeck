/* SPDX-License-Identifier: GPL-3.0-or-later */
#ifndef MDECK_STEAM_CEF_POOLS_H
#define MDECK_STEAM_CEF_POOLS_H
#include <stddef.h>
#include <stdint.h>

int ios_steam_cef_pa126_image(const unsigned char *mapped, size_t size);
/* Called before spawning a helper whose installed pair was verified/patched.
 * Completes the native cage hold before other child threads can use its tail. */
unsigned int ios_steam_cef_prepare_cage(void);
int ios_steam_cef_cage_request(const char *run, uintptr_t owner, const uint16_t *image, size_t chars,
                              unsigned int machine, uint64_t hint, uint64_t size, unsigned int type,
                              unsigned int protect, uint64_t host_limit);
void ios_steam_cef_pool_image(const char *run, uintptr_t owner, const uint16_t *image, size_t chars,
                              unsigned int machine, const unsigned char *mapped, size_t size);
void ios_steam_cef_pool_forget(const char *run, uintptr_t owner);
/* The callback must reserve exactly base/size without replacing another view.
 * It returns the actual backend status; no shortened or soft reservation. */
typedef unsigned int (*ios_steam_cef_fixed_reserve)(void *context, uint64_t base, uint64_t size);
typedef unsigned int (*ios_steam_cef_release_pool)(void *context, uint64_t base, uint64_t size);
/* Early holds stay mapped until the Wine callback registers the same pages as
 * a reserved view. A failed four-pool preparation releases only its own holds. */
int ios_steam_cef_pool_prepare(uint64_t host_limit, ios_steam_cef_fixed_reserve hold,
                              ios_steam_cef_release_pool release, void *context);
int madeira_steam_cef_prepare_pools(void);
/* The callback receives preparation diagnostics on the calling thread, before
 * Wine has redirected stderr. It must not call back into pool preparation. */
int madeira_steam_cef_prepare_pools_logged(void (*log)(const char *message));
int madeira_steam_cef_prepared_pool_count(void);
unsigned int ios_steam_cef_pool_validate_hold(uint64_t base, uint64_t size);
int ios_steam_cef_pool_take_early(const char *run, uintptr_t owner, const uint16_t *image, size_t chars,
                                 unsigned int machine, uint64_t hint, uint64_t size, unsigned int type,
                                 unsigned int protect, uint64_t host_limit, ios_steam_cef_fixed_reserve adopt,
                                 void *context, uint64_t *placed);
int ios_steam_cef_pool_reserve(const char *run, uintptr_t owner, const uint16_t *image, size_t chars,
                              unsigned int machine, uint64_t hint, uint64_t size, unsigned int type,
                              unsigned int protect, uint64_t host_limit, ios_steam_cef_fixed_reserve reserve,
                              void *context, uint64_t *placed);
void ios_steam_cef_grants_mark_dead(void *peb);
void ios_steam_cef_reap_dead(void);
void ios_steam_cef_reap_dead_wait(uint64_t max_wait_ms);
int ios_steam_cef_has_va_footprint(void);
void ios_steam_cef_pool_release_early(void);
void ios_steam_cef_reap_dead_for_game(int skip_grace);
#endif
