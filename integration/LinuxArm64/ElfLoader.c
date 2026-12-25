// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include "RootImage.h"
#include <string.h>

typedef enum { STATIC_IMAGE, DYNAMIC_PROGRAM, INTERPRETER } ImageRole;

enum {
    ELF_HEADER_SIZE = 64, PROGRAM_HEADER_SIZE = 56,
    ELF_EXEC = 2, ELF_DYN = 3, ELF_AARCH64 = 183,
    SEG_LOAD = 1, SEG_DYNAMIC = 2, SEG_INTERP = 3,
    DYN_NULL = 0, DYN_NEEDED = 1, DYN_AUXILIARY = 0x7ffffffd, DYN_FILTER = 0x7fffffff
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

static bool contains(uint64_t start, uint64_t len, uint64_t offset, uint64_t n) {
    return offset >= start && n <= len && offset - start <= len - n;
}

// Like Linux, leave static PIE relocations to the guest's startup code. In
// particular, adjusting RELR slots here would add the load bias twice.
static NGStatus check_dynamic(const uint8_t *elf, size_t size, const uint8_t *ph, ImageRole role) {
    uint64_t offset = le64(ph + 8), len = le64(ph + 32);
    if (!len || len % 16 || len > le64(ph + 40) || !contains(0, size, offset, len))
        return NG_BAD_SEGMENT;
    for (uint64_t i = 0; i < len; i += 16) {
        uint64_t tag = le64(elf + offset + i);
        if (tag == DYN_NULL) return NG_RUNNING;
        if ((tag == DYN_NEEDED && role != DYNAMIC_PROGRAM) || tag == DYN_AUXILIARY || tag == DYN_FILTER)
            return NG_UNSUPPORTED_ELF;
    }
    return NG_BAD_SEGMENT;
}

static NGStatus load_image(NGGuest *g, const uint8_t *elf, size_t size, ImageRole role) {
    if (!g || !elf || size < ELF_HEADER_SIZE ||
        elf[0] != 0x7f || elf[1] != 'E' || elf[2] != 'L' || elf[3] != 'F')
        return NG_INVALID_ELF;
    const uint16_t kind = le16(elf + 16);
    if (role == INTERPRETER && kind != ELF_DYN) return NG_UNSUPPORTED_ELF;
    if (elf[4] != 2 || elf[5] != 1 || (elf[7] != 0 && elf[7] != 3) ||
        (kind != ELF_EXEC && kind != ELF_DYN) || le16(elf + 18) != ELF_AARCH64)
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

    const uint8_t *dynamic = NULL;
    bool has_interp = false;
    const NGRootEntry *loader = NULL;
    if (g->root && role == STATIC_IMAGE) {
        for (size_t i = 0; i < phnum; ++i) {
            if (le32(elf + phoff + i * PROGRAM_HEADER_SIZE) == SEG_INTERP)
                role = DYNAMIC_PROGRAM;
        }
    }
    uint64_t bias = kind == ELF_DYN ? 4u * 1024 * 1024 : 0;
    if (role == INTERPRETER) bias = 60u * 1024 * 1024;
    for (size_t i = 0; i < phnum; ++i) {
        const uint8_t *ph = elf + phoff + i * PROGRAM_HEADER_SIZE;
        const uint32_t type = le32(ph);
        if (type == SEG_INTERP) {
            uint64_t offset = le64(ph + 8), len = le64(ph + 32);
            if (role != DYNAMIC_PROGRAM || has_interp || len < 2 || len > 4096 ||
                !contains(0, size, offset, len) || elf[offset + len - 1] ||
                memchr(elf + offset, 0, len - 1) || elf[offset] != '/')
                return NG_UNSUPPORTED_ELF;
            const char *path = (const char *)elf + offset;
            if (g->root) {
                int id = ng_root_resolve(g->root, 0, path, true);
                loader = ng_root_entry(g->root, id);
                if (!loader || (loader->mode & 0170000) != 0100000)
                    return NG_MISSING_INTERPRETER;
            } else if (strcmp(path, "/lib/ld-musl-aarch64.so.1")) {
                return NG_UNSUPPORTED_ELF;
            }
            has_interp = true;
        }
        if (type == SEG_DYNAMIC) {
            if (kind != ELF_DYN && role != DYNAMIC_PROGRAM) return NG_UNSUPPORTED_ELF;
            if (dynamic) return NG_BAD_SEGMENT;
            NGStatus status = check_dynamic(elf, size, ph, role);
            if (status != NG_RUNNING) return status;
            dynamic = ph;
        } else if (type == SEG_LOAD && kind == ELF_DYN && le64(ph + 48) > bias) {
            bias = le64(ph + 48);
        }
    }
    if ((kind == ELF_DYN || role == DYNAMIC_PROGRAM) && !dynamic) return NG_UNSUPPORTED_ELF;
    if (role == DYNAMIC_PROGRAM && !has_interp) return NG_UNSUPPORTED_ELF;
    if ((kind == ELF_DYN && !entry) || entry > UINT64_MAX - bias) return NG_BAD_ENTRY;

    bool has_load = false, has_entry = false, dynamic_mapped = false;
    uint64_t phdr = 0;
    for (size_t i = 0; i < phnum; ++i) {
        const uint8_t *ph = elf + phoff + i * PROGRAM_HEADER_SIZE;
        if (le32(ph) != SEG_LOAD) continue;

        const uint32_t flags = le32(ph + 4);
        const uint64_t offset = le64(ph + 8);
        const uint64_t addr = le64(ph + 16);
        const uint64_t filesz = le64(ph + 32);
        const uint64_t memsz = le64(ph + 40);
        const uint64_t align = le64(ph + 48);
        if (filesz > memsz || !contains(0, size, offset, filesz) ||
            addr > UINT64_MAX - bias ||
            offset % NG_PAGE_SIZE != addr % NG_PAGE_SIZE ||
            (align > 1 && ((align & (align - 1)) || offset % align != addr % align)))
            return NG_BAD_SEGMENT;

        if (role == INTERPRETER && !contains(60u << 20, 3u << 20, bias + addr, memsz))
            return NG_BAD_SEGMENT;
        if (role == DYNAMIC_PROGRAM && !contains(0, 32u << 20, bias + addr, memsz))
            return NG_BAD_SEGMENT;
        NGStatus status = ng_map_segment(g, bias + addr, elf + offset, filesz, memsz, flags);
        if (status != NG_RUNNING) return status;
        has_load = true;
        if (!(flags & NG_R)) continue;
        if ((flags & NG_X) && contains(addr, filesz, entry, 4)) has_entry = true;
        if (!phdr && contains(offset, filesz, phoff, phnum * PROGRAM_HEADER_SIZE))
            phdr = bias + addr + (phoff - offset);
        if (dynamic && contains(offset, filesz, le64(dynamic + 8), le64(dynamic + 32)) &&
            le64(dynamic + 16) == addr + (le64(dynamic + 8) - offset))
            dynamic_mapped = true;
    }
    if (!has_load) return NG_INVALID_ELF;
    if (dynamic && !dynamic_mapped) return NG_BAD_SEGMENT;
    if (!has_entry || (entry & 3)) return NG_BAD_ENTRY;
    if (role == INTERPRETER) {
        g->interpreter_base = bias;
        g->interpreter_entry = bias + entry;
        return NG_RUNNING;
    }
    g->phdr = phdr;
    g->phnum = phnum;
    g->load_bias = bias;
    g->report.pc = bias + entry;
    if (loader) return load_image(g, loader->data, loader->size, INTERPRETER);
    return NG_RUNNING;
}

NGStatus ng_load_elf(NGGuest *g, const uint8_t *elf, size_t size) {
    return load_image(g, elf, size, STATIC_IMAGE);
}

NGStatus ng_load_pair(NGGuest *g, const uint8_t *elf, size_t size,
                      const uint8_t *interp, size_t interp_size) {
    NGStatus status = load_image(g, elf, size, DYNAMIC_PROGRAM);
    return status == NG_RUNNING ? load_image(g, interp, interp_size, INTERPRETER) : status;
}
