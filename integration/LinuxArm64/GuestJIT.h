// SPDX-License-Identifier: GPL-3.0-or-later
#ifndef MDECK_GUEST_JIT_H
#define MDECK_GUEST_JIT_H

#include "NativeGuest.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct NGJITCache NGJITCache;
typedef void (*NGJITEntry)(uint64_t registers[31]);

// The publisher owns code memory. Copy the temporary bytes synchronously,
// perform the platform's cache synchronization, and return an RX entry or NULL.
// No guest instruction bytes are mapped as host instructions.
typedef struct {
    void *context;
    NGJITEntry (*publish)(void *context, const uint8_t *code, size_t size);
    void (*release)(void *context, NGJITEntry entry);
} NGJITHooks;

typedef struct {
    uint64_t compiled, hits, instructions, rejected;
    uint64_t vector_instructions, memory_instructions, branches, syscalls, links, fallback;
} NGJITStats;

// Opt-in, one owner. A cache must outlive its attachment. Detach with NULL
// before destroying a live session's cache. Fork and exec start unattached.
NGJITCache *ng_jit_create(NGJITHooks hooks);
NGJITCache *ng_jit_create_arena(void *rx, void *rw, size_t capacity);
NGJITCache *ng_jit_create_host(void);
void ng_jit_attach(NGGuest *guest, NGJITCache *cache);
NGJITStats ng_jit_stats(const NGJITCache *cache);
void ng_jit_free(NGJITCache *cache);

// Also available for offline inspection on a non-AArch64 build machine.
enum { NG_JIT_MAX_OPS = 16, NG_JIT_BUFFER = 576 };
size_t ng_jit_emit_vector_arm64(const uint32_t *ops, size_t count, uint8_t code[NG_JIT_BUFFER]);
size_t ng_jit_emit_arm64(const uint32_t *ops, size_t count, uint8_t code[NG_JIT_BUFFER]);

#ifdef __cplusplus
}
#endif
#endif
