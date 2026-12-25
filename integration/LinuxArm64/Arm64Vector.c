// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <math.h>
#include <string.h>

// The diagnostic uses little-endian hosts. Lanes need not be naturally aligned.
static uint64_t lane(const uint8_t *p, unsigned bytes) {
    uint64_t x = 0;
    memcpy(&x, p, bytes);
    return x;
}

static void store(uint8_t *p, unsigned bytes, uint64_t value) {
    memcpy(p, &value, bytes);
}

static uint64_t sext(uint64_t value, unsigned bytes) {
    uint64_t sign = UINT64_C(1) << (8 * bytes - 1);
    return (value ^ sign) - sign;
}

static uint64_t fp_constant(unsigned imm, unsigned bytes) {
    unsigned fraction = bytes == 8 ? 52 : 23;
    unsigned bias = bytes == 8 ? 1023 : 127;
    unsigned exponent = bias + (imm & 64 ? 0 : 4) + ((imm >> 4) & 3) - 3;
    return ((uint64_t)(imm >> 7) << (8 * bytes - 1)) |
           ((uint64_t)exponent << fraction) | ((uint64_t)(imm & 15) << (fraction - 4));
}

static double read_fp(const uint8_t *p, unsigned bytes) {
    if (bytes == 4) {
        float value;
        memcpy(&value, p, 4);
        return value;
    }
    double value;
    memcpy(&value, p, 8);
    return value;
}

static void write_fp(uint8_t *out, unsigned bytes, double value) {
    if (bytes == 4) {
        float x = (float)value;
        memcpy(out, &x, 4);
    } else memcpy(out, &value, 8);
}

// Avoid undefined host casts for NaNs and out-of-range inputs. ARM conversions saturate.
static uint64_t truncate_fp(NGGuest *g, double value, bool u, bool wide) {
    double limit = u ? (wide ? 0x1p64 : 0x1p32) : (wide ? 0x1p63 : 0x1p31);
    double integral = trunc(value);
    if (isnan(value) || integral >= limit || integral < (u ? 0 : -limit)) {
        g->fpsr |= 1; // IOC
        if (isnan(value)) return 0;
        if (value < 0) return u ? 0 : wide ? UINT64_C(1) << 63 : UINT32_C(1) << 31;
        return u ? wide ? UINT64_MAX : UINT32_MAX : wide ? INT64_MAX : INT32_MAX;
    }
    uint64_t x = u ? (uint64_t)integral : (uint64_t)(int64_t)integral;
    if (integral != value) g->fpsr |= 16;
    return wide ? x : (uint32_t)x;
}

// Scalar arithmetic uses the host's default rounding. Exception flags are partial.
static NGStatus scalar_fp(NGGuest *g, uint32_t op) {
    unsigned rd = op & 31, rn = (op >> 5) & 31, rm = (op >> 16) & 31;
    unsigned bytes = (op & 0x400000) ? 8 : 4;
    const uint8_t *a = g->v[rn], *b = g->v[rm];
    uint8_t out[16] = {0};
    if ((op & 0xffa00c00u) == 0x1e200c00) { // FCSEL
        memcpy(out, ng_condition(g->nzcv, (op >> 12) & 15) ? a : b, bytes);
    } else if ((op & 0xffbffc00u) == 0x1e214000 || (op & 0xffbffc00u) == 0x1e20c000) {
        memcpy(out, a, bytes);
        if (op & 0x10000) out[bytes - 1] ^= 128; // FNEG
        else out[bytes - 1] &= 127; // FABS
    } else if (g->fpcr != 0) return NG_UNSUPPORTED_INSTRUCTION;
    else if ((op & 0xffbffc00u) == 0x1e21c000u) { // FSQRT S/D
        double x = read_fp(a, bytes);
        if (x < 0) g->fpsr |= 1;
        write_fp(out, bytes, bytes == 4 ? sqrtf((float)x) : sqrt(x));
    } else if ((op & 0xffa0fc07u) == 0x1e202000) { // FCMP, FCMPE
        if ((op & 8) && rm) return NG_UNSUPPORTED_INSTRUCTION;
        double x = read_fp(a, bytes), y = op & 8 ? 0 : read_fp(b, bytes);
        if (isnan(x) || isnan(y)) {
            g->nzcv = 0x30000000;
            if (op & 16) g->fpsr |= 1;
        } else g->nzcv = x == y ? 0x60000000 : x < y ? 0x80000000 : 0x20000000;
        return NG_RUNNING;
    } else if ((op & 0xffa0cc00u) == 0x1e200800) {
        double x = read_fp(a, bytes), y = read_fp(b, bytes), value;
        switch ((op >> 12) & 3) {
            case 0: value = x * y; break;
            case 1:
                if (isnan(x)) value = x;
                else if (y == 0) {
                    if (x == 0) {
                        value = NAN;
                        g->fpsr |= 1;
                    } else {
                        value = signbit(x) == signbit(y) ? INFINITY : -INFINITY;
                        if (isfinite(x)) g->fpsr |= 2; // DZC
                    }
                } else value = bytes == 4 ? (float)x / (float)y : x / y;
                break;
            case 2: value = x + y; break;
            default: value = x - y; break;
        }
        write_fp(out, bytes, value);
    } else if ((op & 0xffe00000u) == 0x1f400000) { // FMADD, FMSUB
        double x = read_fp(a, 8), y = read_fp(b, 8);
        double z = read_fp(g->v[(op >> 10) & 31], 8);
        write_fp(out, 8, fma(op & 0x8000 ? -x : x, y, z));
    } else if ((op & 0xfffffc00u) == 0x1e22c000 || (op & 0xfffffc00u) == 0x1e624000) {
        write_fp(out, 12 - bytes, read_fp(a, bytes)); // FCVT S/D
    } else if ((op & 0x7fbefc00u) == 0x1e220000 || (op & 0xdfbffc00u) == 0x5e21d800) {
        bool simd = (op & 0x40000000) != 0;
        bool u = (op & (simd ? 0x20000000u : 0x10000u)) != 0;
        bool wide = simd ? bytes == 8 : op >> 31;
        uint64_t x = simd ? lane(a, bytes) : rn == 31 ? 0 : g->x[rn];
        if (!wide) x = u ? (uint32_t)x : sext((uint32_t)x, 4);
        if (bytes == 8) write_fp(out, 8, u ? (double)x : (double)(int64_t)x);
        else write_fp(out, 4, u ? (float)x : (float)(int64_t)x);
    } else if ((op & 0x7fbefc00u) == 0x1e380000 || (op & 0xdfbffc00u) == 0x5ea1b800) {
        bool simd = (op & 0x40000000) != 0;
        bool u = (op & (simd ? 0x20000000u : 0x10000u)) != 0;
        uint64_t value = truncate_fp(g, read_fp(a, bytes), u, simd ? bytes == 8 : op >> 31);
        if (!simd) {
            if (rd != 31) g->x[rd] = value;
            return NG_RUNNING;
        }
        store(out, bytes, value);
    } else return NG_UNSUPPORTED_INSTRUCTION;
    memcpy(g->v[rd], out, 16);
    return NG_RUNNING;
}

static bool immediate(uint32_t op, unsigned count, const uint8_t *old, uint8_t *out) {
    unsigned mode = (op >> 12) & 15;
    unsigned imm = ((op >> 11) & 224) | ((op >> 5) & 31);
    bool invert = (op >> 29) & 1;
    unsigned bytes;
    uint64_t value;
    if (mode == 15) { // FMOV
        if (invert && count == 8) return false;
        bytes = invert ? 8 : 4;
        value = fp_constant(imm, bytes);
    } else if (mode == 14) { // MOVI byte, or 64-bit mask
        for (unsigned i = 0; i < count; ++i)
            out[i] = invert ? -(int)((imm >> (i % 8)) & 1) : (uint8_t)imm;
        return true;
    } else {
        bytes = mode >= 8 && mode < 12 ? 2 : 4;
        unsigned shift = mode >= 12 ? (mode - 11) * 8 : ((mode >> 1) & 3) * 8;
        value = (uint64_t)imm << shift;
        if (mode >= 12) value |= (UINT64_C(1) << shift) - 1;
        if (invert) value = ~value;
    }
    for (unsigned i = 0; i < count; i += bytes) {
        uint64_t x = value;
        if (mode < 12 && (mode & 1)) // ORR or BIC
            x = invert ? lane(old + i, bytes) & value : lane(old + i, bytes) | value;
        store(out + i, bytes, x);
    }
    return true;
}

static bool shift_vector(uint32_t op, unsigned count, const uint8_t *a,
                         const uint8_t *old, uint8_t *out) {
    unsigned imm = (op >> 16) & 127;
    if (imm < 8) return false;
    unsigned width = imm >= 64 ? 8 : imm >= 32 ? 4 : imm >= 16 ? 2 : 1;
    unsigned upper = count == 16 ? 8 : 0;
    unsigned right = width * 16 - imm;
    unsigned left = imm - width * 8;
    if ((op >> 28) & 1) { // Scalar D
        if (width != 8) return false;
        count = 8;
    } else if (width == 8 && count == 8) return false;
    switch (op & 0x2000fc00u) {
        case 0x8400: // SHRN, SHRN2
            if (width == 8) return false;
            memcpy(out, old, upper);
            for (unsigned i = 0; i < 8; i += width)
                store(out + upper + i, width, lane(a + 2*i, 2*width) >> right);
            break;
        case 0xa400: case 0x2000a400: // SSHLL, USHLL, including upper half
            if (width == 8) return false;
            for (unsigned i = 0; i < 8; i += width) {
                uint64_t v = lane(a + upper + i, width);
                if (!(op & 0x20000000)) v = sext(v, width);
                store(out + 2*i, 2*width, v << left);
            }
            break;
        case 0x5400: case 0x0400: case 0x20000400: // SHL, SSHR, USHR
            for (unsigned i = 0; i < count; i += width) {
                uint64_t v = lane(a + i, width);
                if (op & 0x4000) v <<= left;
                else {
                    uint64_t fill = (op & 0x20000000) ? 0 : sext(v, width) >> 63;
                    v = right == 64 ? 0 : v >> right;
                    if (fill) v |= UINT64_MAX << (width * 8 - right);
                }
                store(out + i, width, v);
            }
            break;
        default: return false;
    }
    return true;
}

static bool binary(uint32_t op, unsigned count, const uint8_t *a, const uint8_t *b,
                   const uint8_t *old, uint8_t *out) {
    unsigned size = (op >> 22) & 3, width = 1u << size;
    unsigned code = (op >> 11) & 31;
    bool u = (op >> 29) & 1;
    if (code == 3) { // Bytewise logical ops reuse the size field.
        for (unsigned i = 0; i < count; ++i) {
            unsigned x = a[i], y = b[i], z = old[i];
            switch (size + 4*u) {
                case 0: out[i] = x & y; break;
                case 1: out[i] = x & ~y; break;
                case 2: out[i] = x | y; break;
                case 3: out[i] = x | ~y; break;
                case 4: out[i] = x ^ y; break;
                case 5: out[i] = (x & z) | (y & ~z); break;
                case 6: out[i] = (x & y) | (z & ~y); break;
                case 7: out[i] = (x & ~y) | (z & y); break;
            }
        }
        return true;
    }
    if (width == 8 && (count == 8 || code == 12 || code == 13 ||
                      code == 19 || code == 20 || code == 21)) return false;
    for (unsigned i = 0; i < count; i += width) {
        uint64_t x, y;
        if (code == 20 || code == 21 || code == 23) { // Pairwise min, max, add
            const uint8_t *p = (i < count/2 ? a : b) + (2*i % count);
            x = lane(p, width);
            y = lane(p + width, width);
        } else {
            x = lane(a + i, width);
            y = lane(b + i, width);
        }
        uint64_t sign = u ? 0 : UINT64_C(1) << (width * 8 - 1);
        bool gt = (x ^ sign) > (y ^ sign);
        uint64_t result;
        switch (code) {
            case 6: result = gt ? UINT64_MAX : 0; break;
            case 7: result = (gt || x == y) ? UINT64_MAX : 0; break;
            case 12: case 20: result = gt ? x : y; break;
            case 13: case 21: result = gt ? y : x; break;
            case 16: result = u ? x - y : x + y; break;
            case 17: result = (u ? x == y : (x & y) != 0) ? UINT64_MAX : 0; break;
            case 19: if (u) return false; result = x * y; break;
            case 23: if (u) return false; result = x + y; break;
            default: return false;
        }
        store(out + i, width, result);
    }
    return true;
}

NGStatus ng_vector(NGGuest *g, uint32_t op) {
    unsigned rd = op & 31, rn = (op >> 5) & 31, rm = (op >> 16) & 31;
    unsigned count = (op & 0x40000000u) ? 16 : 8;
    unsigned width = 1u << ((op >> 22) & 3);
    const uint8_t *a = g->v[rn], *b = g->v[rm], *old = g->v[rd];
    uint64_t src = rn == 31 ? 0 : g->x[rn];
    uint8_t out[16] = {0};
    uint32_t key = op & 0xfffffc00u;
    if (key == 0x9e660000 || key == 0x1e260000 || key == 0x9eae0000) { // FMOV to GPR
        if (rd != 31) g->x[rd] = lane(a + (key == 0x9eae0000 ? 8 : 0), key == 0x1e260000 ? 4 : 8);
        return NG_RUNNING;
    } else if (key == 0x9e670000 || key == 0x1e270000 || key == 0x9eaf0000) {
        if (key == 0x9eaf0000) memcpy(out, old, 8);
        store(out + (key == 0x9eaf0000 ? 8 : 0), key == 0x1e270000 ? 4 : 8, src);
    } else if ((op & 0xffa01fe0u) == 0x1e201000) {
        unsigned n = (op & 0x400000) ? 8 : 4;
        store(out, n, fp_constant((op >> 13) & 255, n));
    } else if (key == 0x1e604000 || key == 0x1e204000) {
        memcpy(out, a, key == 0x1e604000 ? 8 : 4);
    } else if ((op & 0x9ff80c00u) == 0x0f000400) {
        if (!immediate(op, count, old, out)) return NG_UNSUPPORTED_INSTRUCTION;
    } else if ((op & 0x9f800400u) == 0x0f000400 || (op & 0xdf800400u) == 0x5f000400) {
        if (!shift_vector(op, count, a, old, out)) return NG_UNSUPPORTED_INSTRUCTION;
    } else if ((op & 0x9fe08400u) == 0x0e000400 || (op & 0xffe0fc00u) == 0x5e000400) {
        unsigned bytes = rm & (0u - rm);
        if (!bytes || bytes > 8) return NG_UNSUPPORTED_INSTRUCTION;
        unsigned offset = (rm - bytes) / 2;
        unsigned mode = (op >> 11) & 15;
        if (op & 0x20000000) { // INS element
            if (count != 16 || mode % bytes) return NG_UNSUPPORTED_INSTRUCTION;
            memcpy(out, old, 16);
            memcpy(out + offset, a + mode, bytes);
        } else if (mode == 5 || mode == 7) { // SMOV / UMOV
            if (mode == 5 ? bytes >= count/2 : (bytes == 8) != (count == 16))
                return NG_UNSUPPORTED_INSTRUCTION;
            uint64_t x = lane(a + offset, bytes);
            if (mode == 5) x = sext(x, bytes);
            if (rd != 31) g->x[rd] = count == 16 ? x : (uint32_t)x;
            return NG_RUNNING;
        } else if (mode == 3 && count == 16) {
            memcpy(out, old, 16);
            store(out + offset, bytes, src);
        } else if (mode <= 1) { // DUP
            if (op & 0x10000000) count = bytes;
            else if (bytes == 8 && count == 8) return NG_UNSUPPORTED_INSTRUCTION;
            uint64_t value = mode ? src : lane(a + offset, bytes);
            for (unsigned i = 0; i < count; i += bytes) store(out + i, bytes, value);
        } else return NG_UNSUPPORTED_INSTRUCTION;
    } else if ((op & 0x9f200400u) == 0x0e200400) {
        if (!binary(op, count, a, b, old, out)) return NG_UNSUPPORTED_INSTRUCTION;
    } else if ((op & 0xbf3ffc00u) == 0x0e212800 || (op & 0xbf20fc00u) == 0x0e204000) {
        // XTN or ADDHN. The 2 forms preserve the low 64 bits of the destination.
        if (width == 8) return NG_UNSUPPORTED_INSTRUCTION;
        unsigned upper = count - 8;
        memcpy(out, old, upper);
        for (unsigned i = 0; i < 8; i += width) {
            uint64_t x = lane(a + i*2, width*2);
            if (op & 0x4000) x = (x + lane(b + i*2, width*2)) >> (8*width);
            store(out + upper + i, width, x);
        }
    } else if ((op & 0xbf20fc00u) == 0x2e201000) { // UADDW
        if (width == 8) return NG_UNSUPPORTED_INSTRUCTION;
        for (unsigned i = 0; i < 8; i += width)
            store(out + 2*i, 2*width, lane(a + 2*i, 2*width) + lane(b + count - 8 + i, width));
    } else if ((op & 0xbf20bc00u) == 0x0e001800) { // UZP1, UZP2
        if (count == width) return NG_UNSUPPORTED_INSTRUCTION;
        unsigned offset = (op & 0x4000) ? width : 0;
        for (unsigned i = 0; i < count/2; i += width) {
            memcpy(out + i, a + 2*i + offset, width);
            memcpy(out + i + count/2, b + 2*i + offset, width);
        }
    } else if ((op & 0x9f3ffc00u) == 0x0e200800 || (op & 0xbf3ffc00u) == 0x0e201800) {
        unsigned group = (op & 0x1000) ? 2 : (op & 0x20000000) ? 4 : 8;
        if (width >= group) return NG_UNSUPPORTED_INSTRUCTION;
        for (unsigned i = 0; i < count; i += width)
            memcpy(out + i, a + (i ^ (group - width)), width); // REV16/32/64
    } else if ((op & 0xbffffc00u) == 0x0e205800) { // CNT
        for (unsigned i = 0; i < count; ++i)
            for (unsigned x = a[i]; x; x &= x - 1) ++out[i];
    } else if ((op & 0xbffffc00u) == 0x2e205800) { // MVN
        for (unsigned i = 0; i < count; ++i) out[i] = ~a[i];
    } else if ((op & 0xbf3ffc00u) == 0x0e209800 || key == 0x5ee09800) { // CMEQ #0
        if (key == 0x5ee09800) count = 8;
        else if (width == 8 && count == 8) return NG_UNSUPPORTED_INSTRUCTION;
        for (unsigned i = 0; i < count; i += width)
            store(out + i, width, lane(a + i, width) ? 0 : UINT64_MAX);
    } else if (key == 0x7ee08800) { // CMGE Dd, Dn, #0
        store(out, 8, (a[7] & 128) ? 0 : UINT64_MAX);
    } else if (key == 0x5ef1b800) { // ADDP Dd, Vn.2D
        store(out, 8, lane(a, 8) + lane(a + 8, 8));
    } else if ((op & 0xbf3ffc00u) == 0x2e31a800 || (op & 0xbf3ffc00u) == 0x2e30a800 ||
               (op & 0xbf3ffc00u) == 0x0e31b800) { // UMINV, UMAXV, ADDV
        if (width == 8 || (width == 4 && count == 8)) return NG_UNSUPPORTED_INSTRUCTION;
        uint64_t result = lane(a, width);
        for (unsigned i = width; i < count; i += width) {
            uint64_t x = lane(a + i, width);
            if (!(op & 0x20000000)) result += x;
            else if ((op & 0x10000) ? (x < result) : (x > result)) result = x;
        }
        store(out, width, result);
    } else if ((op & 0xbfe08400u) == 0x2e000000) { // EXT
        unsigned offset = (op >> 11) & 15;
        if (offset >= count) return NG_UNSUPPORTED_INSTRUCTION;
        memcpy(out, a + offset, count - offset);
        memcpy(out + count - offset, b, offset);
    } else return scalar_fp(g, op);
    memcpy(g->v[rd], out, 16);
    return NG_RUNNING;
}
