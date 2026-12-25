// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"

static uint64_t ones(unsigned width) {
    return UINT64_MAX >> (64 - width);
}

static uint64_t sext(uint64_t value, unsigned width) {
    uint64_t sign = UINT64_C(1) << (width - 1);
    return ((value & ones(width)) ^ sign) - sign;
}

static uint64_t reg(const NGGuest *g, unsigned n) {
    return n == 31 ? 0 : g->x[n];
}

static uint64_t shift(uint64_t v, unsigned kind, unsigned amount, unsigned width) {
    uint64_t mask = ones(width);
    v &= mask;
    if (!amount) return v;
    switch (kind) {
        case 0: return (v << amount) & mask;
        case 1: return v >> amount;
        case 2: return sext(v >> amount, width - amount) & mask;
        default: return ((v >> amount) | (v << (width - amount))) & mask;
    }
}

// An immediate is one rotated run of ones replicated at power-of-two intervals.
static bool logical_immediate(uint32_t i, unsigned width, uint64_t *out) {
    unsigned s = (i >> 10) & 63;
    unsigned n = (i >> 22) & 1;
    unsigned period = 64;
    while (period > 1 && !(((n << 6) | (63 - s)) & period)) period >>= 1;
    if (period < 2 || period > width) return false;
    unsigned count = (s & (period - 1)) + 1;
    if (count == period) return false;
    uint64_t v = shift(ones(count), 3, (i >> 16) & (period - 1), period);
    for (; period < width; period *= 2) v |= v << period;
    *out = v;
    return true;
}

static uint32_t nz(uint64_t v, uint64_t sign) {
    return !v ? 0x40000000u : (v & sign) ? 0x80000000u : 0;
}

// Subtraction is AddWithCarry(a, NOT(b), carry). Inputs are width-limited.
static uint64_t arithmetic(NGGuest *g, uint64_t a, uint64_t b, unsigned width,
                           bool sub, bool carry, bool flags) {
    uint64_t mask = ones(width);
    if (sub) b ^= mask;
    uint64_t v = (a + b + carry) & mask;
    if (flags) {
        uint64_t sign = UINT64_C(1) << (width - 1);
        bool c = v < a || (carry && v == a);
        bool overflow = (~(a ^ b) & (a ^ v) & sign) != 0;
        g->nzcv = nz(v, sign) | (c ? 0x20000000u : 0) | (overflow ? 0x10000000u : 0);
    }
    return v;
}

static uint64_t reverse(uint64_t v, unsigned op, unsigned width) {
    if (op == 0) {
        uint64_t reversed = 0;
        for (unsigned j = 0; j < width; ++j) {
            reversed = (reversed << 1) | (v & 1);
            v >>= 1;
        }
        return reversed;
    }
    const uint64_t bytes = UINT64_C(0x00ff00ff00ff00ff);
    const uint64_t halves = UINT64_C(0x0000ffff0000ffff);
    v = ((v & bytes) << 8) | ((v >> 8) & bytes);
    if (op > 1) v = ((v & halves) << 16) | ((v >> 16) & halves);
    if (op > 2) v = (v << 32) | (v >> 32);
    return v;
}

static uint64_t divide(uint64_t a, uint64_t b, unsigned width, bool is_signed) {
    if (!b) return 0;
    if (!is_signed) return a / b;
    // Unsigned magnitudes also handle the architectural INT_MIN / -1 result.
    uint64_t sign = UINT64_C(1) << (width - 1);
    uint64_t x = a & sign ? -a & ones(width) : a;
    uint64_t y = b & sign ? -b & ones(width) : b;
    return (a ^ b) & sign ? -(x / y) : x / y;
}

NGStatus ng_integer(NGGuest *g, uint32_t i) {
    unsigned width = i >> 31 ? 64 : 32;
    uint64_t mask = ones(width);
    unsigned rd = i & 31, rn = (i >> 5) & 31, rm = (i >> 16) & 31;
    unsigned op = (i >> 29) & 3;
    unsigned imm6 = (i >> 10) & 63;
    unsigned kind = (i >> 22) & 3;
    bool sub = op & 2, flags = op & 1, sp = false;
    uint64_t a = reg(g, rn) & mask, b = reg(g, rm) & mask;
    uint64_t result;

    if ((i & 0x9f000000u) == 0x90000000u) { // ADRP
        uint32_t imm = (((i >> 5) & 0x7ffffu) << 2) | op;
        result = (g->report.pc & ~UINT64_C(4095)) + (sext(imm, 21) << 12);
    } else if ((i & 0x1f800000u) == 0x12800000u) { // MOVN/Z/K
        unsigned pos = ((i >> 21) & 3) * 16;
        if (pos >= width || op == 1) return NG_UNSUPPORTED_INSTRUCTION;
        result = (uint64_t)((i >> 5) & 65535) << pos;
        if (op == 0) result = ~result;
        if (op == 3) result |= reg(g, rd) & ~(UINT64_C(65535) << pos);
    } else if ((i & 0x1f800000u) == 0x13000000u) { // SBFM/BFM/UBFM
        unsigned r = (i >> 16) & 63;
        if (op == 3 || (kind & 1) != (i >> 31) || r >= width || imm6 >= width)
            return NG_UNSUPPORTED_INSTRUCTION;
        unsigned pos = r > imm6 ? width - r : 0;
        unsigned start = r > imm6 ? 0 : r;
        unsigned count = imm6 + 1 - start;
        result = ((a >> start) & ones(count)) << pos;
        if (op == 0) result = sext(result, pos + count);
        if (op == 1) result |= reg(g, rd) & ~(ones(count) << pos);
    } else if ((i & 0x7fa00000u) == 0x13800000u) { // EXTR
        if ((kind & 1) != (i >> 31) || imm6 >= width) return NG_UNSUPPORTED_INSTRUCTION;
        result = imm6 ? (a << (width - imm6)) | (b >> imm6) : b;
    } else if ((i & 0x1f800000u) == 0x12000000u || (i & 0x1f000000u) == 0x0a000000u) {
        if (i & (1u << 28)) { // Logical immediate
            if (!logical_immediate(i, width, &b)) return NG_UNSUPPORTED_INSTRUCTION;
            sp = op != 3;
        } else { // Logical shifted register
            if (imm6 >= width) return NG_UNSUPPORTED_INSTRUCTION;
            b = shift(b, kind, imm6, width);
            if (i & (1u << 21)) b ^= mask;
        }
        result = op == 1 ? a | b : op == 2 ? a ^ b : a & b;
        if (op == 3) g->nzcv = nz(result, UINT64_C(1) << (width - 1));
    } else if ((i & 0x1f000000u) == 0x0b000000u) { // ADD/SUB
        if (i & (1u << 21)) { // Extended register
            unsigned amount = imm6 & 7;
            if (kind || amount > 4) return NG_UNSUPPORTED_INSTRUCTION;
            unsigned bits = 8u << ((imm6 >> 3) & 3);
            if (rn == 31) a = g->sp & mask;
            b = (imm6 & 32) ? sext(b, bits) : b & ones(bits);
            b = (b << amount) & mask;
            sp = !flags;
        } else {
            if (kind == 3 || imm6 >= width) return NG_UNSUPPORTED_INSTRUCTION;
            b = shift(b, kind, imm6, width);
        }
        result = arithmetic(g, a, b, width, sub, sub, flags);
    } else if ((i & 0x1fe0fc00u) == 0x1a000000u) { // ADC/SBC
        result = arithmetic(g, a, b, width, sub, (g->nzcv >> 29) & 1, flags);
    } else if ((i & 0x3fe00410u) == 0x3a400000u) { // CCMN/CCMP
        if (ng_condition(g->nzcv, (i >> 12) & 15))
            arithmetic(g, a, (i & 0x800) ? rm : b, width, sub, sub, true);
        else g->nzcv = (i & 15) << 28;
        return NG_RUNNING;
    } else if ((i & 0x3fe00800u) == 0x1a800000u) { // CSEL/CSINC/CSINV/CSNEG
        if (ng_condition(g->nzcv, (i >> 12) & 15)) result = a;
        else result = (sub ? ~b : b) + (imm6 & 1);
    } else if ((i & 0x7fff0000u) == 0x5ac00000u) {
        if (imm6 <= 3 && !(imm6 == 3 && width == 32)) { // RBIT/REV
            result = reverse(a, imm6, width);
        } else if (imm6 == 4 || imm6 == 5) { // CLZ/CLS
            if (imm6 == 5 && (a >> (width - 1))) a ^= mask;
            result = a ? (unsigned)__builtin_clzll(a) - (64 - width) : width;
            if (imm6 == 5) --result;
        } else return NG_UNSUPPORTED_INSTRUCTION;
    } else if ((i & 0x7fe00000u) == 0x1ac00000u) {
        if (imm6 == 2 || imm6 == 3) result = divide(a, b, width, imm6 == 3);
        else if (imm6 >= 8 && imm6 <= 11) result = shift(a, imm6 - 8, b & (width - 1), width);
        else return NG_UNSUPPORTED_INSTRUCTION;
    } else if ((i & 0x7f000000u) == 0x1b000000u) {
        unsigned mode = (i >> 21) & 7;
        if (mode && width != 64) return NG_UNSUPPORTED_INSTRUCTION;
        if (mode == 2 || mode == 6) { // SMULH/UMULH
            if (imm6 != 31) return NG_UNSUPPORTED_INSTRUCTION;
            result = (uint64_t)(((__uint128_t)a * b) >> 64);
            if (mode == 2) {
                if (a >> 63) result -= b;
                if (b >> 63) result -= a;
            }
        } else { // MADD/MSUB and their widening variants
            if (mode == 1) { a = sext(a, 32); b = sext(b, 32); }
            else if (mode == 5) { a &= UINT32_MAX; b &= UINT32_MAX; }
            else if (mode) return NG_UNSUPPORTED_INSTRUCTION;
            uint64_t acc = reg(g, imm6 & 31);
            result = (imm6 & 32) ? acc - a * b : acc + a * b;
        }
    } else return NG_UNSUPPORTED_INSTRUCTION;

    if (rd != 31) g->x[rd] = result & mask;
    else if (sp) g->sp = result & mask;
    return NG_RUNNING;
}
