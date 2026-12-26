// SPDX-License-Identifier: GPL-3.0-or-later
// This backend receives the 32 x 16-byte vector file, never a guest address.
// Match all non-register bits except Q. Only instructions with the same
// integer semantics on AdvSIMD, SSE2 and ng_vector are eligible.
static uint8_t jit_vector_opcode(uint32_t op) {
    if ((op & 0x40000000u) == 0 && (op & 0x00c00000u) == 0x00c00000u)
        return 0; // ADD/SUB .1d is reserved.
    switch (op & 0xbfe0fc00u) {
    case 0x0e201c00: return 0xdb; // AND
    case 0x0e601c00: return 0xdf; // BIC
    case 0x0ea01c00: return 0xeb; // ORR
    case 0x2e201c00: return 0xef; // EOR
    case 0x0e208400: return 0xfc; // ADD
    case 0x0e608400: return 0xfd;
    case 0x0ea08400: return 0xfe;
    case 0x0ee08400: return 0xd4;
    case 0x2e208400: return 0xf8; // SUB
    case 0x2e608400: return 0xf9;
    case 0x2ea08400: return 0xfa;
    case 0x2ee08400: return 0xfb;
    case 0x0e609c00: return 0xd5; // MUL .4h/.8h
    case 0x2e206400: return 0xde; // UMAX bytes
    case 0x2e206c00: return 0xda; // UMIN bytes
    case 0x0e606400: return 0xee; // SMAX halfwords
    case 0x0e606c00: return 0xea; // SMIN halfwords
    case 0x2e208c00: return 0x74; // CMEQ
    case 0x2e608c00: return 0x75;
    case 0x2ea08c00: return 0x76;
    case 0x0e203400: return 0x64; // CMGT
    case 0x0e603400: return 0x65;
    case 0x0ea03400: return 0x66;
    default: return 0;
    }
}

static bool jit_vector_supported(uint32_t op) {
    return jit_vector_opcode(op) != 0;
}

static void jit_vec_word(uint8_t **p, uint32_t word) {
    memcpy(*p, &word, sizeof word);
    *p += sizeof word;
}

// Leave an accumulator in q0/xmm0 when the next operation reads it as
// operand one and replaces it. PANDN swaps operands on SSE2.
static bool jit_vec_chain(unsigned rd, uint32_t next) {
    return (next & 31) == rd && ((next >> 5) & 31) == rd &&
           ((next >> 16) & 31) != rd && jit_vector_opcode(next) != 0xdf;
}

size_t ng_jit_emit_vector_arm64(const uint32_t *ops, size_t count,
                                uint8_t code[NG_JIT_BUFFER]) {
    if (!ops || !code || !count || count > NG_JIT_MAX_OPS) return 0;
    _Static_assert(NG_JIT_BUFFER >= 8 + 16 * NG_JIT_MAX_OPS, "vector AArch64 buffer");
    uint8_t *p = code;
    jit_vec_word(&p, 0xd503245fu); // bti c
    bool carry = false;
    unsigned held = 32;
    for (size_t i = 0; i < count; ++i) {
        uint32_t op = ops[i];
        if (!jit_vector_supported(op)) return 0;
        unsigned rd = op & 31, rn = (op >> 5) & 31, rm = (op >> 16) & 31;
        if (!carry) jit_vec_word(&p, 0x3dc00000u | (rn << 10)); // ldr q0,[x0,#rn*16]
        if (held != rm) jit_vec_word(&p, 0x3dc00001u | (rm << 10)); // ldr q1,[x0,#rm*16]
        jit_vec_word(&p, (op & 0xffe0fc00u) | 0x10000u); // vd=vn=0, vm=1
        held = rm == rd ? 32 : rm;
        carry = i + 1 < count && jit_vec_chain(rd, ops[i + 1]);
        if (!carry) jit_vec_word(&p, 0x3d800000u | (rd << 10)); // str q0,[x0,#rd*16]
    }
    jit_vec_word(&p, 0xd65f03c0u);
    return (size_t)(p - code);
}

#if defined(__x86_64__) || defined(_M_X64)
// MOVDQU accepts the guest register array at its natural alignment.
static void jit_vec_mov(uint8_t **p, bool load, unsigned xmm, unsigned guest) {
#ifdef _WIN32
    const unsigned arg = 1; // rcx
#else
    const unsigned arg = 7; // rdi
#endif
    *(*p)++ = 0xf3;
    *(*p)++ = 0x0f;
    *(*p)++ = load ? 0x6f : 0x7f;
    *(*p)++ = (uint8_t)(0x80 | (xmm << 3) | arg);
    jit_vec_word(p, guest * 16);
}
#endif

static size_t jit_emit_vector(const uint32_t *ops, size_t count, uint8_t code[NG_JIT_BUFFER]) {
#if defined(__aarch64__) || defined(_M_ARM64) || defined(__arm64__)
    return ng_jit_emit_vector_arm64(ops, count, code);
#elif defined(__x86_64__) || defined(_M_X64)
    if (!ops || !code || !count || count > NG_JIT_MAX_OPS) return 0;
    _Static_assert(NG_JIT_BUFFER >= 5 + 32 * NG_JIT_MAX_OPS, "vector SSE2 buffer");
    uint8_t *p = code;
    jit_vec_word(&p, 0xfa1e0ff3u); // endbr64
    bool carry = false;
    unsigned held = 32;
    for (size_t i = 0; i < count; ++i) {
        uint32_t op = ops[i];
        uint8_t opcode = jit_vector_opcode(op);
        if (!opcode) return 0;
        unsigned rd = op & 31, rn = (op >> 5) & 31, rm = (op >> 16) & 31;
        bool reverse = opcode == 0xdf; // PANDN negates its first operand.
        unsigned rhs = reverse ? rn : rm;
        if (!carry) jit_vec_mov(&p, true, 0, reverse ? rm : rn);
        if (held != rhs) jit_vec_mov(&p, true, 1, rhs);
        jit_vec_word(&p, 0xc1000f66u | ((uint32_t)opcode << 16)); // xmm0, xmm1
        if (!(op & 0x40000000u)) jit_vec_word(&p, 0xc07e0ff3u); // movq xmm0,xmm0
        held = rhs == rd ? 32 : rhs;
        carry = i + 1 < count && jit_vec_chain(rd, ops[i + 1]);
        if (!carry) jit_vec_mov(&p, false, 0, rd);
    }
    *p++ = 0xc3;
    return (size_t)(p - code);
#else
    (void)ops; (void)count; (void)code;
    return 0;
#endif
}
