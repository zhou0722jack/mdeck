// SPDX-License-Identifier: GPL-3.0-or-later
// Predecoded scalar transfers. Only guest registers and offsets live in the
// cache; each access observes the current mapping through ng_read/ng_write.
enum {
    JM_LOAD = 1, JM_SIGN = 2, JM_NARROW = 4, JM_WRITEBACK = 8,
    JM_POST = 16, JM_PAIR = 32, JM_INDEX = 64
};

typedef struct {
    int16_t offset;
    uint8_t rn, rt, rt2, width, flags, extend;
} NGJITMemory;

static bool jit_memory_decode(uint32_t op, NGJITMemory *out) {
    unsigned size = op >> 30;
    NGJITMemory m = {.rn = (op >> 5) & 31, .rt = op & 31};
    if ((op & 0x3e000000u) == 0x28000000u) { // Integer pair.
        unsigned mode = (op >> 23) & 3;
        bool load = (op >> 22) & 1;
        if (size == 3 || (size == 1 && (!load || !mode))) return false;
        m.width = size == 2 ? 8 : 4;
        m.rt2 = (op >> 10) & 31;
        if (load && m.rt == m.rt2) return false;
        m.flags = JM_PAIR | (load ? JM_LOAD : 0) | (size == 1 ? JM_SIGN : 0);
        if (mode & 1) m.flags |= JM_WRITEBACK;
        if (mode == 1) m.flags |= JM_POST;
        int imm = (int)((op >> 15) & 127);
        m.offset = ((imm ^ 64) - 64) * m.width;
    } else if ((op & 0x3e000000u) == 0x38000000u) {
        unsigned kind = (op >> 22) & 3;
        if ((kind == 3 && size >= 2) || (kind == 2 && size == 3)) return false;
        m.width = 1u << size;
        if (kind) m.flags |= JM_LOAD;
        if (kind >= 2) m.flags |= JM_SIGN;
        if (kind == 3) m.flags |= JM_NARROW;
        if (op & (1u << 24)) {
            m.offset = ((op >> 10) & 4095) << size;
        } else if (op & (1u << 21)) {
            if (((op >> 10) & 3) != 2 || !(op & (1u << 14))) return false;
            m.flags |= JM_INDEX;
            m.rt2 = (op >> 16) & 31;
            m.extend = (op >> 13) & 7;
            m.offset = (op >> 12) & 1 ? (int)size : 0;
        } else {
            unsigned mode = (op >> 10) & 3;
            if (mode == 2) return false; // Unprivileged accesses stay in the interpreter.
            if (mode) m.flags |= JM_WRITEBACK;
            if (mode == 1) m.flags |= JM_POST;
            int imm = (int)((op >> 12) & 511);
            m.offset = (imm ^ 256) - 256;
        }
    } else return false;
    if ((m.flags & JM_WRITEBACK) && m.rn != 31 &&
        (m.rn == m.rt || ((m.flags & JM_PAIR) && m.rn == m.rt2))) return false;
    *out = m;
    return true;
}

static uint64_t jit_mem_reg(const NGGuest *g, unsigned r) {
    return r == 31 ? 0 : g->x[r];
}

static uint64_t jit_mem_value(uint64_t x, const NGJITMemory *m) {
    if (m->flags & JM_SIGN) {
        uint64_t sign = UINT64_C(1) << (8 * m->width - 1);
        x = (x ^ sign) - sign;
    }
    return (m->flags & JM_NARROW) ? (uint32_t)x : x;
}

static bool jit_mem_access(NGGuest *g, const NGJITMemory *m) {
    uint64_t *base = m->rn == 31 ? &g->sp : &g->x[m->rn];
    uint64_t delta = (uint64_t)m->offset;
    if (m->flags & JM_INDEX) {
        uint64_t idx = jit_mem_reg(g, m->rt2);
        if (m->extend == 2) idx = (uint32_t)idx;
        if (m->extend == 6) idx = (uint64_t)(int64_t)(int32_t)idx;
        delta = idx << m->offset;
    }
    uint64_t adjusted = *base + delta;
    uint64_t addr = (m->flags & JM_POST) ? *base : adjusted;
    unsigned width = m->width;
    if (m->flags & JM_PAIR) {
        // Validate and commit both halves as a single guest memory operation.
        uint8_t pair[16];
        if (m->flags & JM_LOAD) {
            if (!ng_read(g, addr, pair, width * 2, NG_R)) return false;
            uint64_t a = 0, b = 0;
            memcpy(&a, pair, width);
            memcpy(&b, pair + width, width);
            if (m->rt != 31) g->x[m->rt] = jit_mem_value(a, m);
            if (m->rt2 != 31) g->x[m->rt2] = jit_mem_value(b, m);
        } else {
            uint64_t a = jit_mem_reg(g, m->rt), b = jit_mem_reg(g, m->rt2);
            memcpy(pair, &a, width);
            memcpy(pair + width, &b, width);
            if (!ng_write(g, addr, pair, width * 2)) return false;
        }
    } else if (m->flags & JM_LOAD) {
        uint64_t x = 0;
        if (!ng_read(g, addr, &x, width, NG_R)) return false;
        if (m->rt != 31) g->x[m->rt] = jit_mem_value(x, m);
    } else {
        uint64_t x = jit_mem_reg(g, m->rt);
        if (!ng_write(g, addr, &x, width)) return false;
    }
    if (m->flags & JM_WRITEBACK) *base = adjusted;
    return true;
}

static bool jit_memory_step(NGGuest *g, const NGJITMemory *decoded, const uint32_t *ops,
                            size_t count, uint32_t *slice) {
    NGReport *r = &g->report;
    if (r->status != NG_RUNNING || !*slice || !count || r->steps >= g->step_limit) return false;
    if (count > *slice) count = *slice;
    if (count > g->step_limit - r->steps) count = g->step_limit - r->steps;
    for (size_t i = 0; i < count; ++i) {
        r->instruction = ops[i];
        ++r->steps;
        --*slice;
        if (!jit_mem_access(g, &decoded[i])) {
            r->status = NG_DATA_FAULT;
            break;
        }
        r->pc += 4;
    }
    return true;
}
