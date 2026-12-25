// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <string.h>

static uint64_t reg(const NGGuest *g, unsigned n) {
    return n == 31 ? 0 : g->x[n];
}

static void put(NGGuest *g, unsigned n, uint64_t x) {
    if (n != 31) g->x[n] = x;
}

static uint64_t *base(NGGuest *g, uint32_t op) {
    unsigned rn = (op >> 5) & 31;
    return rn == 31 ? &g->sp : &g->x[rn];
}

static uint64_t sx(uint64_t value, unsigned bits) {
    const uint64_t sign = UINT64_C(1) << (bits - 1);
    return (value ^ sign) - sign;
}

// Stage the whole transfer to preserve both destinations if the second page faults.
static NGStatus transfer(NGGuest *g, uint64_t addr, unsigned rt, unsigned rt2,
                         unsigned bytes, bool vector, bool load, bool sign, bool narrow) {
    uint8_t buf[32];
    unsigned count = rt2 == 32 ? 1 : 2;
    if (load && !ng_read(g, addr, buf, bytes * count, NG_R)) return NG_DATA_FAULT;
    for (unsigned i = 0; i < count; ++i) {
        const unsigned t = i ? rt2 : rt;
        uint8_t *p = buf + i * bytes;
        if (vector) {
            if (load) {
                memset(g->v[t], 0, 16);
                memcpy(g->v[t], p, bytes);
            } else {
                memcpy(p, g->v[t], bytes);
            }
        } else if (load) {
            uint64_t x = 0;
            memcpy(&x, p, bytes);
            if (sign) x = sx(x, bytes * 8);
            put(g, t, narrow ? (uint32_t)x : x);
        } else {
            uint64_t x = reg(g, t);
            memcpy(p, &x, bytes);
        }
    }
    if (!load && !ng_write(g, addr, buf, bytes * count)) return NG_DATA_FAULT;
    return NG_RUNNING;
}

static NGStatus single(NGGuest *g, uint32_t op) {
    const bool vector = (op >> 26) & 1;
    const unsigned size = op >> 30, kind = (op >> 22) & 3;
    const unsigned mode = (op >> 10) & 3;
    const unsigned scale = vector && kind >= 2 ? 4 : size;
    const bool load = vector ? (kind & 1) : kind != 0;
    const bool prefetch = !vector && size == 3 && kind == 2;
    if ((vector && kind >= 2 && size != 0) || (!vector && kind == 3 && size >= 2))
        return NG_UNSUPPORTED_INSTRUCTION;
    uint64_t *rn = base(g, op);
    uint64_t addr = *rn, offset;
    bool writeback = false;
    if (op & (1u << 24)) {
        offset = ((op >> 10) & 4095) << scale;
    } else if (op & (1u << 21)) {
        const unsigned option = (op >> 13) & 7;
        if (mode != 2 || !(option & 2)) return NG_UNSUPPORTED_INSTRUCTION;
        offset = reg(g, (op >> 16) & 31);
        if (option == 2) offset = (uint32_t)offset;
        if (option == 6) offset = sx((uint32_t)offset, 32);
        if (op & (1u << 12)) offset <<= scale;
    } else {
        if ((vector && mode == 2) || (prefetch && mode)) return NG_UNSUPPORTED_INSTRUCTION;
        offset = sx((op >> 12) & 511, 9);
        writeback = mode & 1;
    }
    if (prefetch) return NG_RUNNING;
    const uint64_t adjusted = addr + offset;
    if (!writeback || mode == 3) addr = adjusted;
    NGStatus status = transfer(g, addr, op & 31, 32, 1u << scale, vector, load,
                               kind >= 2, kind == 3);
    if (writeback && status == NG_RUNNING) *rn = adjusted;
    return status;
}

static NGStatus pair(NGGuest *g, uint32_t op) {
    const bool vector = (op >> 26) & 1, load = (op >> 22) & 1;
    const unsigned size = op >> 30, mode = (op >> 23) & 3;
    const bool sign = !vector && size == 1;
    if (size == 3 || (sign && (!load || !mode))) return NG_UNSUPPORTED_INSTRUCTION;
    const unsigned bytes = vector ? 4u << size : (size == 2 ? 8 : 4);
    uint64_t *rn = base(g, op);
    const uint64_t adjusted = *rn + sx((op >> 15) & 127, 7) * bytes;
    NGStatus status = transfer(g, mode == 1 ? *rn : adjusted, op & 31, (op >> 10) & 31,
                               bytes, vector, load, sign, false);
    if ((mode & 1) && status == NG_RUNNING) *rn = adjusted;
    return status;
}

static NGStatus literal(NGGuest *g, uint32_t op) {
    const bool vector = (op >> 26) & 1;
    const unsigned size = op >> 30;
    if (size == 3) return vector ? NG_UNSUPPORTED_INSTRUCTION : NG_RUNNING; // PRFM
    const unsigned bytes = vector ? 4u << size : (size == 1 ? 8 : 4);
    const uint64_t addr = g->report.pc + sx((op >> 5) & 0x7ffff, 19) * 4;
    return transfer(g, addr, op & 31, 32, bytes, vector, true, size == 2, false);
}

// Guest tasks execute serially. A shared-page write in another process must
// still invalidate a reservation even if it restores the original value.
static NGStatus exclusive(NGGuest *g, uint32_t op) {
    const unsigned size = op >> 30;
    const bool ordered = (op >> 23) & 1, load = (op >> 22) & 1, two = (op >> 21) & 1;
    const unsigned rs = (op >> 16) & 31, rt = op & 31, rt2 = (op >> 10) & 31;
    const uint64_t addr = *base(g, op);
    const bool cas = two && (ordered || size < 2);
    const bool casp = cas && !ordered;
    const unsigned bytes = casp ? 4u << size : 1u << size;
    const unsigned total = (two && !ordered) ? 2 * bytes : bytes;
    if (addr & (total - 1)) return NG_DATA_FAULT;
    if (cas) {
        if (rt2 != 31 || (casp && ((rs | rt) & 1))) return NG_UNSUPPORTED_INSTRUCTION;
        uint8_t old[16], expected[16], desired[16];
        if (!ng_read(g, addr, old, total, NG_R)) return NG_DATA_FAULT;
        for (unsigned i = 0; i <= (unsigned)casp; ++i) {
            uint64_t a = reg(g, rs + i), b = reg(g, rt + i);
            memcpy(expected + i * bytes, &a, bytes);
            memcpy(desired + i * bytes, &b, bytes);
        }
        if (!memcmp(old, expected, total) && !ng_write(g, addr, desired, total))
            return NG_DATA_FAULT;
        for (unsigned i = 0; i <= (unsigned)casp; ++i) {
            uint64_t x = 0;
            memcpy(&x, old + i * bytes, bytes);
            put(g, rs + i, x);
        }
        return NG_RUNNING;
    }
    if ((!two && rt2 != 31) || ((ordered || load) && rs != 31))
        return NG_UNSUPPORTED_INSTRUCTION;
    if (!ordered && !load) {
        bool match = g->exclusive_addr == addr && g->exclusive_size == total &&
                     addr / NG_PAGE_SIZE < NG_PAGE_COUNT &&
                     ng_page_version(&g->pages[addr / NG_PAGE_SIZE]) == g->exclusive_version;
        g->exclusive_size = 0;
        if (!match) {
            put(g, rs, 1);
            return NG_RUNNING;
        }
    }
    NGStatus status = transfer(g, addr, rt, two ? rt2 : 32, bytes, false, load, false, false);
    if (!ordered && status == NG_RUNNING) {
        if (load) {
            g->exclusive_addr = addr;
            g->exclusive_size = (uint8_t)total;
            g->exclusive_version = ng_page_version(&g->pages[addr / NG_PAGE_SIZE]);
        } else put(g, rs, 0);
    }
    return status;
}

static NGStatus atomic_op(NGGuest *g, uint32_t op) {
    const unsigned bytes = 1u << (op >> 30), rs = (op >> 16) & 31;
    const uint64_t addr = *base(g, op);
    const unsigned kind = (op >> 12) & 15;
    if (kind == 12 && rs == 31 && ((op >> 22) & 3) == 2) // LDAPR
        return transfer(g, addr, op & 31, 32, bytes, false, true, false, false);
    if (kind > 8) return NG_UNSUPPORTED_INSTRUCTION;
    uint64_t old = 0, value;
    if ((addr & (bytes - 1)) || !ng_read(g, addr, &old, bytes, NG_R)) return NG_DATA_FAULT;
    const uint64_t x = reg(g, rs) & (UINT64_MAX >> (64 - bytes * 8));
    const uint64_t sign = UINT64_C(1) << (bytes * 8 - 1);
    switch (kind) {
        case 0: value = old + x; break;
        case 1: value = old & ~x; break;
        case 2: value = old ^ x; break;
        case 3: value = old | x; break;
        case 4: value = (old ^ sign) > (x ^ sign) ? old : x; break;
        case 5: value = (old ^ sign) < (x ^ sign) ? old : x; break;
        case 6: value = old > x ? old : x; break;
        case 7: value = old < x ? old : x; break;
        default: value = x; break; // SWP
    }
    if (!ng_write(g, addr, &value, bytes)) return NG_DATA_FAULT;
    put(g, op & 31, old);
    return NG_RUNNING;
}

// Multi-register LD1/ST1 use consecutive vectors. LD2/3/4 and their stores
// interleave elements, and the single-structure forms address a lane or broadcast.
static NGStatus structure(NGGuest *g, uint32_t op) {
    const unsigned rt = op & 31, rm = (op >> 16) & 31;
    const unsigned q = (op >> 30) & 1, size = (op >> 10) & 3;
    const bool lane_form = (op >> 24) & 1, post = (op >> 23) & 1;
    const bool load = (op >> 22) & 1, r = (op >> 21) & 1;
    const unsigned width = 8u << q;
    unsigned bytes = 1u << size, lane = 0, count;
    bool replicate = false, interleave = false;
    if (!post && rm) return NG_UNSUPPORTED_INSTRUCTION;
    if (lane_form) {
        unsigned scale = (op >> 14) & 3, s = (op >> 12) & 1;
        count = 1 + r + ((op >> 12) & 2);
        if (scale == 3) {
            if (s || !load) return NG_UNSUPPORTED_INSTRUCTION;
            replicate = true;
        } else {
            if ((scale == 1 && (size & 1)) || (scale == 2 && (size > 1 || (size && s))))
                return NG_UNSUPPORTED_INSTRUCTION;
            if (scale == 2 && size) scale = 3;
            bytes = 1u << scale;
            lane = ((q << 3) | (s << 2) | size) >> scale;
        }
    } else {
        if (r) return NG_UNSUPPORTED_INSTRUCTION;
        switch ((op >> 12) & 15) {
            case 7: count = 1; break;
            case 10: count = 2; break;
            case 6: count = 3; break;
            case 2: count = 4; break;
            case 8: count = 2; interleave = true; break;
            case 4: count = 3; interleave = true; break;
            case 0: count = 4; interleave = true; break;
            default: return NG_UNSUPPORTED_INSTRUCTION;
        }
        if (interleave && bytes == 8 && !q) return NG_UNSUPPORTED_INSTRUCTION;
    }
    uint8_t buf[64];
    const unsigned total = count * (lane_form ? bytes : width);
    uint64_t *rn = base(g, op);
    if (load && !ng_read(g, *rn, buf, total, NG_R)) return NG_DATA_FAULT;
    for (unsigned i = 0; i < count; ++i) {
        uint8_t *v = g->v[(rt + i) & 31];
        if (load && (!lane_form || replicate) && !q) memset(v + 8, 0, 8);
        const unsigned lanes = lane_form && !replicate ? 1 : width / bytes;
        for (unsigned j = 0; j < lanes; ++j) {
            unsigned offset = lane_form ? i * bytes : interleave ? (j * count + i) * bytes
                                                               : i * width + j * bytes;
            uint8_t *dst = v + (lane + j) * bytes;
            if (load) memcpy(dst, buf + offset, bytes);
            else memcpy(buf + offset, dst, bytes);
        }
    }
    if (!load && !ng_write(g, *rn, buf, total)) return NG_DATA_FAULT;
    if (post) *rn += rm == 31 ? total : reg(g, rm);
    return NG_RUNNING;
}

NGStatus ng_load_store(NGGuest *g, uint32_t op) {
    if ((op & 0xbe000000u) == 0x0c000000u) return structure(g, op);
    if ((op & 0x3f000000u) == 0x08000000u) return exclusive(g, op);
    if ((op & 0x3f200c00u) == 0x38200000u) return atomic_op(g, op);
    if ((op & 0x3b000000u) == 0x18000000u) return literal(g, op);
    if ((op & 0x3a000000u) == 0x28000000u) return pair(g, op);
    if ((op & 0x3a000000u) == 0x38000000u) return single(g, op);
    return NG_UNSUPPORTED_INSTRUCTION;
}
