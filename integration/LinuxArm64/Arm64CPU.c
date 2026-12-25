// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"

// Register 31 denotes SP for address bases and non-flag-setting ADD/SUB,
// but the zero register for ordinary data operands.
static uint64_t reg(const NGGuest *g, unsigned n) {
    return n == 31 ? 0 : g->x[n];
}

static uint64_t base(const NGGuest *g, unsigned n) {
    return n == 31 ? g->sp : g->x[n];
}

static void put(NGGuest *g, unsigned n, uint64_t value) {
    if (n != 31) g->x[n] = value;
}

static uint64_t sign_extend(uint64_t bits, unsigned width) {
    const uint64_t sign = UINT64_C(1) << (width - 1);
    return (bits ^ sign) - sign;
}

static void add_sub(NGGuest *g, uint32_t insn, uint64_t mask) {
    const bool sub = (insn >> 30) & 1;
    const bool flags = (insn >> 29) & 1;
    const unsigned rd = insn & 31;
    const uint64_t lhs = base(g, (insn >> 5) & 31) & mask;
    const uint64_t rhs = ((insn >> 10) & 0xfffu) << ((insn & (1u << 22)) ? 12 : 0);
    const uint64_t result = (sub ? lhs - rhs : lhs + rhs) & mask;
    if (flags) {
        const uint64_t sign = mask ^ (mask >> 1);
        const bool carry = sub ? lhs >= rhs : result < lhs;
        const uint64_t different = lhs ^ rhs;
        const bool overflow = ((sub ? different : ~different) & (lhs ^ result) & sign) != 0;
        g->nzcv = ((result & sign) ? 0x80000000u : 0) |
                  (!result ? 0x40000000u : 0) |
                  (carry ? 0x20000000u : 0) |
                  (overflow ? 0x10000000u : 0);
    }
    if (!flags && rd == 31) g->sp = result;
    else put(g, rd, result);
}

bool ng_condition(uint32_t nzcv, unsigned cond) {
    bool n = (nzcv >> 31) != 0, z = (nzcv >> 30) & 1;
    bool c = (nzcv >> 29) & 1, v = (nzcv >> 28) & 1;
    bool test;
    switch (cond >> 1) {
        case 0: test = z; break;
        case 1: test = c; break;
        case 2: test = n; break;
        case 3: test = v; break;
        case 4: test = c && !z; break;
        case 5: test = n == v; break;
        case 6: test = n == v && !z; break;
        default: return true;
    }
    return test != (cond & 1);
}

NGStatus ng_execute(NGGuest *g, uint32_t insn) {
    const unsigned rd = insn & 31;
    const unsigned rn = (insn >> 5) & 31;
    const uint64_t mask = insn >> 31 ? UINT64_MAX : UINT32_MAX;
    const uint64_t pc = g->report.pc;
    uint64_t next = pc + 4;

    if ((insn & 0x7f800000u) == 0x52800000u) { // MOVZ
        const unsigned shift = ((insn >> 21) & 3) * 16;
        if (mask == UINT32_MAX && shift >= 32) return NG_UNSUPPORTED_INSTRUCTION;
        put(g, rd, (uint64_t)((insn >> 5) & 0xffffu) << shift);
    } else if ((insn & 0x7fe0ffe0u) == 0x2a0003e0u) { // MOV (ORR with ZR)
        put(g, rd, reg(g, (insn >> 16) & 31) & mask);
    } else if ((insn & 0x1f800000u) == 0x11000000u) { // ADD/SUB immediate
        add_sub(g, insn, mask);
    } else if ((insn & 0x9f000000u) == 0x10000000u) { // ADR
        const uint32_t imm = (((insn >> 5) & 0x7ffffu) << 2) | ((insn >> 29) & 3);
        put(g, rd, pc + sign_extend(imm, 21));
    } else if ((insn & 0x7c000000u) == 0x14000000u) { // B, BL
        if (insn >> 31) g->x[30] = next;
        next = pc + sign_extend(insn & 0x3ffffffu, 26) * 4;
    } else if ((insn & 0xffdffc1fu) == 0xd61f0000u || // BR, BLR
               (insn & 0xfffffc1fu) == 0xd65f0000u) { // RET
        next = reg(g, rn);
        if (insn & (1u << 21)) g->x[30] = pc + 4;
    } else if ((insn & 0xff000010u) == 0x54000000u) { // B.cond
        if (ng_condition(g->nzcv, insn & 15))
            next = pc + sign_extend((insn >> 5) & 0x7ffffu, 19) * 4;
    } else if ((insn & 0x7e000000u) == 0x36000000u) { // TBZ, TBNZ
        unsigned bit = (insn >> 31) * 32 + ((insn >> 19) & 31);
        if (((reg(g, rd) >> bit) & 1) == ((insn >> 24) & 1))
            next = pc + sign_extend((insn >> 5) & 0x3fffu, 14) * 4;
    } else if ((insn & 0x7e000000u) == 0x34000000u) { // CBZ/CBNZ
        const bool nonzero = (insn >> 24) & 1;
        if (((reg(g, rd) & mask) != 0) == nonzero)
            next = pc + sign_extend((insn >> 5) & 0x7ffffu, 19) * 4;
    } else if (insn == 0xd4000001u) { // SVC #0
        g->exclusive_size = 0;
        if ((uint32_t)g->x[8] == 139) return ng_signal_return(g);
        if ((uint32_t)g->x[8] == 221) {
            int error = ng_execve(g);
            if (!error) return NG_RUNNING; // The new ELF already set the PC.
            g->x[0] = (uint64_t)error;
        } else {
            NGStatus status = ng_syscall(g);
            if (status != NG_RUNNING || g->retry) return status;
        }
    } else if ((insn & 0xfffff0ffu) == 0xd503305fu) { // CLREX
        g->exclusive_size = 0;
    } else if ((insn & 0xfffff01fu) == 0xd503201fu ||
               (insn & 0xfffff0ffu) == 0xd50330bfu ||
               (insn & 0xfffff0ffu) == 0xd503309fu || insn == 0xd5033fdfu) {
        // HINT, DMB, DSB and ISB require no ordering work in this single-thread interpreter.
    } else {
        switch (insn & 0xffffffe0u) {
            case 0xd53bd040u: put(g, rd, g->tpidr); break; // MRS TPIDR_EL0
            case 0xd51bd040u: g->tpidr = reg(g, rd); break;
            case 0xd53b4200u: put(g, rd, g->nzcv); break; // MRS NZCV
            case 0xd51b4200u: g->nzcv = (uint32_t)reg(g, rd) & 0xf0000000u; break;
            case 0xd53b4400u: put(g, rd, g->fpcr); break;
            case 0xd51b4400u: g->fpcr = (uint32_t)reg(g, rd); break;
            case 0xd53b4420u: put(g, rd, g->fpsr); break;
            case 0xd51b4420u: g->fpsr = (uint32_t)reg(g, rd); break;
            case 0xd53b00e0u: put(g, rd, 16); break; // DCZID_EL0: no DC ZVA
            default: {
                NGStatus status;
                switch ((insn >> 25) & 15) {
                    case 4: case 6: case 12: case 14: status = ng_load_store(g, insn); break;
                    case 5: case 8: case 9: case 13: status = ng_integer(g, insn); break;
                    case 7: case 15: status = ng_vector(g, insn); break;
                    default: return NG_UNSUPPORTED_INSTRUCTION;
                }
                if (status != NG_RUNNING) return status;
            }
        }
    }
    g->report.pc = next;
    return NG_RUNNING;
}
