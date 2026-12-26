// SPDX-License-Identifier: GPL-3.0-or-later
#include "GuestJIT.h"
#include <string.h>
#include "GuestJITMemory.inc"
#include "GuestJITVector.inc"

enum { NG_JIT_SLOTS = 64 };
typedef enum {
    BLOCK_EMPTY, BLOCK_SCALAR, BLOCK_VECTOR, BLOCK_MEMORY, BLOCK_BRANCH, BLOCK_SVC, BLOCK_REJECTED
} NGBlockKind;
typedef struct NGBlock {
    uint64_t pc;
    NGJITEntry entry;
    uint32_t count, ops[NG_JIT_MAX_OPS];
    NGBlockKind kind;
    NGJITMemory memory[NG_JIT_MAX_OPS];
    struct NGBlock *successor;
    uint64_t target;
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
    if (!guest) return;
    if (cache) {
        for (unsigned i = 0; i < NG_JIT_SLOTS; ++i)
            if (cache->slots[i].kind == BLOCK_REJECTED) cache->slots[i].kind = BLOCK_EMPTY;
    }
    guest->jit = cache;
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

// The accepted subset neither reads nor writes NZCV. Register 31 is
// allowed as ZR on shifted operands, but never as SP or a destination.
static bool jit_supported(uint32_t op) {
    if ((op & 31) == 31) return false;
    if ((op & 0x1f800000u) == 0x12800000u) // MOVN, MOVZ, MOVK
        return ((op >> 29) & 3) != 1 && ((op >> 31) || !(op & (1u << 22)));
    if ((op & 0x3f800000u) == 0x11000000u) // ADD/SUB immediate
        return ((op >> 5) & 31) != 31;
    if (!(op >> 31) && (op & (1u << 15))) return false; // W shift >= 32
    if ((op & 0x3f200000u) == 0x0b000000u) // ADD/SUB shifted register
        return ((op >> 22) & 3) != 3;
    return (op & 0x1f000000u) == 0x0a000000u && ((op >> 29) & 3) != 3;
}

static void emit_u32(uint8_t **p, uint32_t v) {
    for (int i = 0; i < 4; ++i) *(*p)++ = (uint8_t)(v >> (i * 8));
}

// x0 holds the array. Allocate only x1..x15, keeping guest x18 in the same
// cache as any other guest register. Flush dirty values on eviction or return.
typedef struct {
    uint8_t *p;
    uint8_t owner[16];
    bool dirty[16];
    unsigned cursor;
} JitArmRegs;

static void jit_arm_flush(JitArmRegs *r, unsigned host) {
    if (!r->dirty[host]) return;
    emit_u32(&r->p, 0xf9000000u | (r->owner[host] << 10) | host);
    r->dirty[host] = false;
}

static unsigned jit_arm_reg(JitArmRegs *r, unsigned guest, bool load, unsigned pinA, unsigned pinB) {
    if (guest == 31) return 31;
    for (unsigned i = 1; i <= 15; ++i)
        if (r->owner[i] == guest) return i;
    do {
        r->cursor = r->cursor % 15 + 1;
    } while (r->cursor == pinA || r->cursor == pinB);
    unsigned host = r->cursor;
    jit_arm_flush(r, host);
    r->owner[host] = (uint8_t)guest;
    if (load) emit_u32(&r->p, 0xf9400000u | (guest << 10) | host);
    return host;
}

size_t ng_jit_emit_arm64(const uint32_t *ops, size_t count, uint8_t code[NG_JIT_BUFFER]) {
    if (!ops || !code || !count || count > NG_JIT_MAX_OPS) return 0;
    // Each op causes at most two loads and one eventual store.
    _Static_assert(NG_JIT_BUFFER >= 8 + 16 * NG_JIT_MAX_OPS, "arm64 code capacity");
    JitArmRegs regs = {.p = code};
    memset(regs.owner, 31, sizeof regs.owner);
    emit_u32(&regs.p, 0xd503245fu); // bti c
    for (size_t i = 0; i < count; ++i) {
        uint32_t op = ops[i];
        if (!jit_supported(op)) return 0;
        unsigned rd = op & 31, a = 0, b = 0;
        bool keep = (op & 0x7f800000u) == 0x72800000u;
        if (!(op & (1u << 28)) || (op & (1u << 24))) {
            a = jit_arm_reg(&regs, (op >> 5) & 31, true, 0, 0);
            op = (op & ~(31u << 5)) | (a << 5);
            if (!(op & (1u << 28))) {
                b = jit_arm_reg(&regs, (op >> 16) & 31, true, a, 0);
                op = (op & ~(31u << 16)) | (b << 16);
            }
        }
        unsigned d = jit_arm_reg(&regs, rd, keep, a, b);
        emit_u32(&regs.p, (op & ~31u) | d);
        regs.dirty[d] = true;
    }
    for (unsigned i = 1; i <= 15; ++i) jit_arm_flush(&regs, i);
    emit_u32(&regs.p, 0xd65f03c0u); // ret
    return (size_t)(regs.p - code);
}

#if defined(__x86_64__) || defined(_M_X64)
#ifdef _WIN32
enum { JIT_ARG = 1 }; // rcx
#else
enum { JIT_ARG = 7 }; // rdi
#endif

// Bias the argument by 128 so the whole array fits signed byte offsets.
static uint8_t jit_x64_disp(unsigned guest) { return (uint8_t)(guest * 8 - 128u); }

static void jit_x64_load(uint8_t **p, unsigned dest, unsigned src, bool wide) {
    if (src == 31) {
        *(*p)++ = 0x31; // xor eax,eax or edx,edx
        *(*p)++ = (uint8_t)(0xc0 | dest * 9);
    } else {
        if (wide) *(*p)++ = 0x48;
        *(*p)++ = 0x8b;
        *(*p)++ = (uint8_t)(0x40 | (dest << 3) | JIT_ARG);
        *(*p)++ = jit_x64_disp(src);
    }
}

static size_t jit_emit_x64(const uint32_t *ops, size_t count, uint8_t code[NG_JIT_BUFFER]) {
    _Static_assert(NG_JIT_BUFFER >= 12 + 22 * NG_JIT_MAX_OPS, "x64 code capacity");
    uint8_t *p = code;
    emit_u32(&p, 0xfa1e0ff3u); // endbr64
    *p++ = 0x48; *p++ = 0x81; *p++ = 0xc0 | JIT_ARG;
    emit_u32(&p, 128);
    for (size_t i = 0; i < count; ++i) {
        uint32_t op = ops[i];
        if (!jit_supported(op)) return 0;
        bool wide = op >> 31;
        unsigned rd = op & 31, rn = (op >> 5) & 31;
        unsigned kind = (op >> 29) & 3;
        if (!(op & (1u << 28))) { // register source, shifted into rdx
            jit_x64_load(&p, 0, rn, wide);
            jit_x64_load(&p, 2, (op >> 16) & 31, wide);
            unsigned amount = (op >> 10) & 63;
            if (amount) {
                static const uint8_t shift_modrm[] = {0xe2, 0xea, 0xfa, 0xca};
                if (wide) *p++ = 0x48;
                *p++ = 0xc1; *p++ = shift_modrm[(op >> 22) & 3]; *p++ = (uint8_t)amount;
            }
            if (op & (1u << 21)) {
                if (wide) *p++ = 0x48;
                *p++ = 0xf7; *p++ = 0xd2; // not rdx
            }
            static const uint8_t logical[] = {0x21, 0x09, 0x31}; // and, or, xor
            if (wide) *p++ = 0x48;
            *p++ = (op & (1u << 24)) ? (kind ? 0x29 : 0x01) : logical[kind];
            *p++ = 0xd0;
        } else if (op & (1u << 24)) { // immediate
            jit_x64_load(&p, 0, rn, wide);
            if (wide) *p++ = 0x48;
            *p++ = kind ? 0x2d : 0x05;
            emit_u32(&p, ((op >> 10) & 0xfff) << ((op & (1u << 22)) ? 12 : 0));
        } else {
            unsigned half = (op >> 21) & 3;
            uint64_t imm = (op >> 5) & 0xffffu;
            if (kind == 3) { // MOVK replaces one halfword. W writes also zero the upper half.
                *p++ = 0x66; *p++ = 0xc7; *p++ = 0x40 | JIT_ARG;
                *p++ = (uint8_t)(jit_x64_disp(rd) + 2 * half);
                *p++ = (uint8_t)imm; *p++ = (uint8_t)(imm >> 8);
                if (!wide) {
                    *p++ = 0xc7; *p++ = 0x40 | JIT_ARG;
                    *p++ = (uint8_t)(jit_x64_disp(rd) + 4);
                    emit_u32(&p, 0);
                }
                continue;
            }
            imm <<= 16 * half;
            if (kind == 0) imm = ~imm;
            if (wide) *p++ = 0x48;
            *p++ = 0xb8;
            emit_u32(&p, (uint32_t)imm);
            if (wide) emit_u32(&p, (uint32_t)(imm >> 32));
        }
        *p++ = 0x48; *p++ = 0x89; *p++ = 0x40 | JIT_ARG;
        *p++ = jit_x64_disp(rd);
    }
    *p++ = 0xc3;
    return (size_t)(p - code);
}
#endif

// Branch destinations are guest PCs. Links are hints to cache slots, never
// direct jumps into code that might have been replaced since the last visit.
static bool jit_branch(uint32_t op, uint64_t pc, uint64_t *target) {
    unsigned bits;
    uint32_t imm;
    if ((op & 0x7c000000u) == 0x14000000u) {
        bits = 26;
        imm = op & 0x3ffffff;
    } else if ((op & 0xff000010u) == 0x54000000u || (op & 0x7e000000u) == 0x34000000u) {
        bits = 19;
        imm = (op >> 5) & 0x7ffff;
    } else if ((op & 0x7e000000u) == 0x36000000u) {
        bits = 14;
        imm = (op >> 5) & 0x3fff;
    } else return false;
    uint64_t sign = UINT64_C(1) << (bits - 1);
    *target = pc + ((imm ^ sign) - sign) * 4;
    return true;
}

static uint64_t jit_next_pc(NGGuest *g, const NGBlock *b) {
    const uint32_t op = b->ops[0];
    const uint64_t fallthrough = b->pc + 4;
    if ((op & 0x7c000000u) == 0x14000000u) {
        if (op >> 31) g->x[30] = fallthrough;
        return b->target;
    }
    if ((op & 0xff000010u) == 0x54000000u)
        return ng_condition(g->nzcv, op & 15) ? b->target : fallthrough;
    const unsigned rt = op & 31;
    uint64_t value = rt == 31 ? 0 : g->x[rt];
    if (op & (1u << 25))
        value &= UINT64_C(1) << (((op >> 26) & 32) | ((op >> 19) & 31));
    else if (!(op >> 31))
        value = (uint32_t)value;
    return (value != 0) == ((op >> 24) & 1) ? b->target : fallthrough;
}

static bool jit_build(NGJITCache *cache, NGBlock *b, uint64_t pc,
                      const uint32_t *ops, size_t count, uint64_t budget) {
    NGBlock next = {.pc = pc, .count = 1};
    if (jit_branch(ops[0], pc, &next.target)) {
        next.kind = BLOCK_BRANCH;
    } else if (ops[0] == 0xd4000001) {
        next.kind = BLOCK_SVC;
    } else if (jit_memory_decode(ops[0], &next.memory[0])) {
        next.kind = BLOCK_MEMORY;
        while (next.count < count && jit_memory_decode(ops[next.count], &next.memory[next.count]))
            ++next.count;
    } else {
        bool vector = jit_vector_supported(ops[0]);
        if (!vector && !jit_supported(ops[0])) return false;
        next.kind = vector ? BLOCK_VECTOR : BLOCK_SCALAR;
        while (next.count < count &&
               (vector ? jit_vector_supported(ops[next.count]) : jit_supported(ops[next.count])))
            ++next.count;
        if (next.count < 2 || next.count > budget) return false;
        uint8_t code[NG_JIT_BUFFER];
        size_t length = 0;
        if (vector) length = jit_emit_vector(ops, next.count, code);
#if defined(__aarch64__) || defined(_M_ARM64) || defined(__arm64__)
        else length = ng_jit_emit_arm64(ops, next.count, code);
#elif defined(__x86_64__) || defined(_M_X64)
        else length = jit_emit_x64(ops, next.count, code);
#endif
        if (length) next.entry = cache->hooks.publish(cache->hooks.context, code, length);
        if (!next.entry) {
            ++cache->stats.rejected;
            next.kind = BLOCK_REJECTED;
        } else ++cache->stats.compiled;
    }
    if (b->entry) cache->hooks.release(cache->hooks.context, b->entry);
    memcpy(next.ops, ops, next.count * sizeof *ops);
    *b = next;
    return true;
}

static bool ng_jit_step(NGGuest *g, uint32_t *slice) {
    NGReport *r = &g->report;
    if (g->threads || g->children || g->parent || g->pending_signals || g->retry)
        return false;
    NGJITCache *cache = g->jit;
    NGBlock *prev = NULL;
    const uint32_t initial = *slice;
    while (*slice && r->steps < g->step_limit && !(r->pc & 3)) {
        if (r->pc >= NG_ADDRESS_SPACE) break;
        NGPage *page = &g->pages[r->pc / NG_PAGE_SIZE];
        if (!page->bytes || !(page->flags & NG_X)) break;
        size_t offset = r->pc % NG_PAGE_SIZE;
        const uint8_t *code = page->bytes + offset;
        NGBlock *b = prev ? prev->successor : NULL;
        bool linked = b && b->pc == r->pc;
        if (!linked) b = &cache->slots[(r->pc >> 2) % NG_JIT_SLOTS];
        uint64_t budget = g->step_limit - r->steps;
        if (*slice < budget) budget = *slice;
        bool hit = b->kind && b->pc == r->pc &&
                   !memcmp(code, b->ops, b->count * sizeof(uint32_t));
        if (!hit) {
            uint32_t ops[NG_JIT_MAX_OPS];
            size_t count = (NG_PAGE_SIZE - offset) / 4;
            if (count > NG_JIT_MAX_OPS) count = NG_JIT_MAX_OPS;
            memcpy(ops, code, count * sizeof *ops);
            if (!jit_build(cache, b, r->pc, ops, count, budget)) break;
        }
        if (b->kind == BLOCK_REJECTED) break;
        if (b->kind != BLOCK_MEMORY && b->count > budget) break;
        if (b->kind == BLOCK_SVC) {
            // Use the guest ABI. Calls which can replace/suspend a task stay
            // in the interpreter so the scheduler sees every transition.
            uint32_t nr = (uint32_t)g->x[8];
            if (nr != 172 && nr != 173 && nr != 178 && !(nr >= 174 && nr <= 177) &&
                nr != 93 && nr != 94 && nr != 64 && nr != 66) break;
            if ((nr == 64 || nr == 66) && !ng_fs_output(g, (uint32_t)g->x[0])) break;
        }
        if (prev) {
            if (linked && hit) ++cache->stats.links;
            prev->successor = b;
        }
        prev = b;
        if (b->kind == BLOCK_MEMORY) {
            uint64_t start = r->steps;
            if (!jit_memory_step(g, b->memory, b->ops, b->count, slice)) break;
            cache->stats.memory_instructions += r->steps - start;
            if (r->status != NG_RUNNING) break;
            continue;
        }
        r->instruction = b->ops[b->count - 1];
        r->steps += b->count;
        *slice -= b->count;
        if (b->kind == BLOCK_BRANCH) {
            r->pc = jit_next_pc(g, b);
            ++cache->stats.branches;
        } else if (b->kind == BLOCK_SVC) {
            g->exclusive_size = 0;
            ++cache->stats.syscalls;
            r->status = ng_syscall(g);
            if (r->status != NG_RUNNING || g->retry) break;
            r->pc += 4;
        } else {
            if (hit) ++cache->stats.hits;
            if (b->kind == BLOCK_VECTOR) {
                b->entry((uint64_t *)(void *)g->v);
                cache->stats.vector_instructions += b->count;
            } else b->entry(g->x);
            cache->stats.instructions += b->count;
            r->pc += 4 * b->count;
        }
    }
    return initial != *slice;
}
