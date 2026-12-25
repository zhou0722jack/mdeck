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
    } else if ((insn & 0xfc000000u) == 0x14000000u) { // B
        next = pc + sign_extend(insn & 0x3ffffffu, 26) * 4;
    } else if ((insn & 0xfffffc1fu) == 0xd61f0000u) { // BR
        next = reg(g, rn);
    } else if ((insn & 0x7e000000u) == 0x34000000u) { // CBZ/CBNZ
        const bool nonzero = (insn >> 24) & 1;
        if (((reg(g, rd) & mask) != 0) == nonzero)
            next = pc + sign_extend((insn >> 5) & 0x7ffffu, 19) * 4;
    } else if ((insn & 0xff800000u) == 0xf9000000u) { // STR/LDR X, unsigned offset
        const uint64_t addr = base(g, rn) + ((insn >> 10) & 0xfffu) * 8;
        uint64_t value;
        if (insn & (1u << 22)) {
            if (!ng_read(g, addr, &value, sizeof value, NG_R)) return NG_DATA_FAULT;
            put(g, rd, value);
        } else {
            value = reg(g, rd);
            if (!ng_write(g, addr, &value, sizeof value)) return NG_DATA_FAULT;
        }
    } else if (insn == 0xd4000001u) { // SVC #0
        NGStatus status = ng_syscall(g);
        if (status != NG_RUNNING) return status;
    } else if (insn != 0xd503201fu) { // NOP
        switch (insn & 0xffffffe0u) {
            case 0xd53bd040u: put(g, rd, g->tpidr); break; // MRS TPIDR_EL0
            case 0xd51bd040u: g->tpidr = reg(g, rd); break;
            case 0xd53b4200u: put(g, rd, g->nzcv); break; // MRS NZCV
            case 0xd51b4200u: g->nzcv = (uint32_t)reg(g, rd) & 0xf0000000u; break;
            default: return NG_UNSUPPORTED_INSTRUCTION;
        }
    }
    g->report.pc = next;
    return NG_RUNNING;
}
