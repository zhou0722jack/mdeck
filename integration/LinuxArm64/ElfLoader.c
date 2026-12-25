// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"

enum {
    ELF_HEADER_SIZE = 64, PROGRAM_HEADER_SIZE = 56,
    ELF_EXEC = 2, ELF_AARCH64 = 183,
    SEG_LOAD = 1, SEG_DYNAMIC = 2, SEG_INTERP = 3
};

// Apple platforms lack <elf.h>, and the caller's image can be unaligned.
static uint16_t le16(const uint8_t *p) {
    return (uint16_t)(p[0] | (uint16_t)p[1] << 8);
}

static uint32_t le32(const uint8_t *p) {
    return le16(p) | (uint32_t)le16(p + 2) << 16;
}

static uint64_t le64(const uint8_t *p) {
    return le32(p) | (uint64_t)le32(p + 4) << 32;
}

NGStatus ng_load_elf(NGGuest *g, const uint8_t *elf, size_t size) {
    if (!g || !elf || size < ELF_HEADER_SIZE ||
        elf[0] != 0x7f || elf[1] != 'E' || elf[2] != 'L' || elf[3] != 'F')
        return NG_INVALID_ELF;
    if (elf[4] != 2 || elf[5] != 1 || (elf[7] != 0 && elf[7] != 3) ||
        le16(elf + 16) != ELF_EXEC || le16(elf + 18) != ELF_AARCH64)
        return NG_UNSUPPORTED_ELF;
    if (elf[6] != 1 || le32(elf + 20) != 1 ||
        le16(elf + 52) != ELF_HEADER_SIZE || le16(elf + 54) != PROGRAM_HEADER_SIZE)
        return NG_INVALID_ELF;

    const uint64_t entry = le64(elf + 24);
    const uint64_t phoff = le64(elf + 32);
    const uint16_t phnum = le16(elf + 56);
    if (phnum == UINT16_MAX) return NG_UNSUPPORTED_ELF; // Extended numbering.
    if (!phnum || phoff < ELF_HEADER_SIZE || phoff > size ||
        phnum > (size - phoff) / PROGRAM_HEADER_SIZE)
        return NG_INVALID_ELF;

    bool has_load = false, has_entry = false;
    for (size_t i = 0; i < phnum; ++i) {
        const uint8_t *ph = elf + phoff + i * PROGRAM_HEADER_SIZE;
        const uint32_t type = le32(ph);
        if (type == SEG_INTERP || type == SEG_DYNAMIC) return NG_UNSUPPORTED_ELF;
        if (type != SEG_LOAD) continue;

        const uint32_t flags = le32(ph + 4);
        const uint64_t offset = le64(ph + 8);
        const uint64_t addr = le64(ph + 16);
        const uint64_t filesz = le64(ph + 32);
        const uint64_t memsz = le64(ph + 40);
        const uint64_t align = le64(ph + 48);
        if (filesz > memsz || offset > size || filesz > size - offset ||
            offset % NG_PAGE_SIZE != addr % NG_PAGE_SIZE ||
            (align > 1 && ((align & (align - 1)) || offset % align != addr % align)))
            return NG_BAD_SEGMENT;

        NGStatus status = ng_map_segment(g, addr, elf + offset, filesz, memsz, flags);
        if (status != NG_RUNNING) return status;
        has_load = true;
        if ((flags & (NG_R | NG_X)) == (NG_R | NG_X) &&
            entry >= addr && filesz >= 4 && entry - addr <= filesz - 4)
            has_entry = true;
    }
    if (!has_load) return NG_INVALID_ELF;
    if (!has_entry || (entry & 3)) return NG_BAD_ENTRY;
    g->report.pc = entry;
    return NG_RUNNING;
}
