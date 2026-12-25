// SPDX-License-Identifier: GPL-3.0-or-later
#include "GuestJIT.h"
#include <string.h>

enum { NG_JIT_SLOTS = 64 };
typedef struct {
    uint64_t pc;
    NGJITEntry entry;
    uint32_t count, ops[NG_JIT_MAX_OPS];
} NGBlock;

struct NGJITCache {
    NGJITHooks hooks;
    NGJITStats stats;
    NGBlock slots[NG_JIT_SLOTS];
};

NGJITCache *ng_jit_create(NGJITHooks hooks) {
    if (!hooks.publish || !hooks.release) return NULL;
    NGJITCache *cache = calloc(1, sizeof *cache);
    if (cache) cache->hooks = hooks;
    return cache;
}

void ng_jit_attach(NGGuest *guest, NGJITCache *cache) {
    if (guest) guest->jit = cache;
}

NGJITStats ng_jit_stats(const NGJITCache *cache) {
    return cache ? cache->stats : (NGJITStats){0};
}

void ng_jit_free(NGJITCache *cache) {
    if (!cache) return;
    for (size_t i = 0; i < NG_JIT_SLOTS; ++i)
        if (cache->slots[i].entry)
            cache->hooks.release(cache->hooks.context, cache->slots[i].entry);
    free(cache);
}

// Only straight-line, register-only operations. No SP, zero register, flags,
// memory, branches or syscalls. Guest x18 is ordinary data in registers[].
static bool jit_supported(uint32_t op) {
    if ((op & 31) == 31) return false;
    if ((op & 0x7f800000u) == 0x52800000u) // MOVZ
        return (op >> 31) || !(op & (1u << 22));
    return (op & 0x3f800000u) == 0x11000000u && ((op >> 5) & 31) != 31;
}

static void emit_u32(uint8_t **p, uint32_t v) {
    for (int i = 0; i < 4; ++i) *(*p)++ = (uint8_t)(v >> (i * 8));
}

size_t ng_jit_emit_arm64(const uint32_t *ops, size_t count, uint8_t code[NG_JIT_BUFFER]) {
    if (!ops || !code || !count || count > NG_JIT_MAX_OPS) return 0;
    _Static_assert(NG_JIT_BUFFER >= 8 + 12 * NG_JIT_MAX_OPS, "arm64 code capacity");
    uint8_t *p = code;
    emit_u32(&p, 0xd503245fu); // bti c
    for (size_t i = 0; i < count; ++i) {
        uint32_t op = ops[i];
        if (!jit_supported(op)) return 0;
        unsigned rd = op & 31, rn = (op >> 5) & 31;
        if (op & (1u << 24)) { // ADD/SUB immediate
            emit_u32(&p, 0xf9400001u | (rn << 10)); // ldr x1,[x0,#rn*8]
            emit_u32(&p, (op & ~0x3ffu) | 0x21u); // rd=rn=1
        } else {
            emit_u32(&p, (op & ~31u) | 1u); // movz w1/x1,...
        }
        emit_u32(&p, 0xf9000001u | (rd << 10)); // str x1,[x0,#rd*8]
    }
    emit_u32(&p, 0xd65f03c0u); // ret
    return (size_t)(p - code);
}

#if defined(__x86_64__) || defined(_M_X64)
// Run the same blocks on the x86-64 development host for differential tests.
static size_t jit_emit_x64(const uint32_t *ops, size_t count, uint8_t code[NG_JIT_BUFFER]) {
    _Static_assert(NG_JIT_BUFFER >= 5 + 20 * NG_JIT_MAX_OPS, "x64 code capacity");
#ifdef _WIN32
    const uint8_t arg = 1; // rcx
#else
    const uint8_t arg = 7; // rdi
#endif
    uint8_t *p = code;
    emit_u32(&p, 0xfa1e0ff3u); // endbr64
    for (size_t i = 0; i < count; ++i) {
        uint32_t op = ops[i];
        if (!jit_supported(op)) return 0;
        if (op & (1u << 24)) {
            if (op >> 31) *p++ = 0x48;
            *p++ = 0x8b; *p++ = 0x80 | arg;
            emit_u32(&p, ((op >> 5) & 31) * 8);
            if (op >> 31) *p++ = 0x48;
            *p++ = (op & (1u << 30)) ? 0x2d : 0x05;
            emit_u32(&p, ((op >> 10) & 0xfff) << ((op & (1u << 22)) ? 12 : 0));
        } else {
            uint64_t imm = (uint64_t)((op >> 5) & 0xffff) << (((op >> 21) & 3) * 16);
            *p++ = 0x48; *p++ = 0xb8;
            emit_u32(&p, (uint32_t)imm);
            emit_u32(&p, (uint32_t)(imm >> 32));
        }
        *p++ = 0x48; *p++ = 0x89; *p++ = 0x80 | arg;
        emit_u32(&p, (op & 31) * 8);
    }
    *p++ = 0xc3;
    return (size_t)(p - code);
}
#endif

static bool ng_jit_step(NGGuest *g, uint32_t *slice) {
    NGReport *r = &g->report;
    if (g->threads || g->children || g->parent || g->pending_signals ||
        g->retry || (r->pc & 3) || *slice < 2 || g->step_limit - r->steps < 2)
        return false;
    NGJITCache *cache = g->jit;
    NGBlock *block = &cache->slots[(r->pc >> 2) % NG_JIT_SLOTS];
    // Revalidate execute permission and exact contents, including after a
    // fixed remap at the same PC. A block never crosses a guest page.
    uint32_t ops[NG_JIT_MAX_OPS];
    size_t n = (NG_PAGE_SIZE - r->pc % NG_PAGE_SIZE) / 4;
    if (n > NG_JIT_MAX_OPS) n = NG_JIT_MAX_OPS;
    if (n < 2 || !ng_read(g, r->pc, ops, n * 4, NG_X)) return false;
    bool hit = block->entry && block->pc == r->pc &&
               !memcmp(ops, block->ops, block->count * 4);
    if (hit) {
        n = block->count;
    } else {
        size_t i = 0;
        while (i < n && jit_supported(ops[i])) ++i;
        n = i;
    }
    if (n < 2 || n > *slice || n > g->step_limit - r->steps) return false;
    if (hit) {
        ++cache->stats.hits;
    } else {
        uint8_t code[NG_JIT_BUFFER];
        size_t size = 0;
#if defined(__aarch64__) || defined(_M_ARM64) || defined(__arm64__)
        size = ng_jit_emit_arm64(ops, n, code);
#elif defined(__x86_64__) || defined(_M_X64)
        size = jit_emit_x64(ops, n, code);
#endif
        NGJITEntry entry = size ? cache->hooks.publish(cache->hooks.context, code, size) : NULL;
        if (!entry) {
            ++cache->stats.rejected;
            return false;
        }
        if (block->entry) cache->hooks.release(cache->hooks.context, block->entry);
        block->pc = r->pc;
        block->count = (uint32_t)n;
        block->entry = entry;
        memcpy(block->ops, ops, n * 4);
        ++cache->stats.compiled;
    }
    block->entry(g->x);
    cache->stats.instructions += n;
    r->instruction = block->ops[n - 1];
    r->steps += n;
    r->pc += 4 * n;
    *slice -= (uint32_t)n;
    return true;
}
