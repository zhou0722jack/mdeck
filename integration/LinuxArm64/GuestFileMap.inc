// SPDX-License-Identifier: GPL-3.0-or-later
// Included by GuestVM.c. Overlay pages retain their own references, so close,
// unlink and fork do not invalidate a live mapping.
static int map_file_page(NGGuest *g, NGPage *page, size_t offset, uint8_t perm, bool shared) {
    uint32_t fd = (uint32_t)g->x[4];
    NGPage backing = {0};
    bool writable = false;
    int error = ng_overlay_mmap(g, fd, offset, &backing, &writable);
    const uint8_t *source = NULL;
    size_t size = 0;
    if (error == -19) { // Immutable NGFS image or synthetic node.
        int64_t result = ng_fs_bytes(g, fd, &source, &size);
        if (result < 0) return (int)result;
        if (offset >= size) size = 0;
        else {
            source += offset;
            size -= offset;
        }
    } else if (!error) {
        source = backing.bytes;
        size = NG_PAGE_SIZE;
    } else if (error != -6) {
        return error;
    }

    if (shared && !writable && (perm & NG_W)) {
        ng_page_drop(&backing);
        return VM_ACCESS;
    }
    if (!size) {
        // Never grant access to a page wholly beyond EOF, even via mprotect.
        ng_page_zero(page, 0, PAST_EOF);
        return 0;
    }
    if (shared && backing.bytes) {
        *page = backing;
        page->flags = perm;
        page->kind = writable ? FILE_SHARED_RW : FILE_SHARED_RO;
        return 0;
    }
    // Private mappings snapshot the current file bytes. An immutable guest
    // image can also be copied for a shared mapping since it cannot change.
    bool ok = ng_page_create(page, perm, shared ? FILE_SHARED_RO : FILE_PRIVATE, shared);
    if (ok) memcpy(page->bytes, source, size < NG_PAGE_SIZE ? size : NG_PAGE_SIZE);
    ng_page_drop(&backing);
    return ok ? 0 : VM_NOMEM;
}

// Overlay writes are coherent immediately. The persistence boundary is an
// explicit snapshot by the session owner, never a guest-specified host path.
static int sync_pages(const NGGuest *g) {
    uint64_t addr = g->x[0], length = g->x[1];
    uint32_t flags = (uint32_t)g->x[2];
    if ((addr % NG_PAGE_SIZE) || (flags & ~7u) || (flags & 5) == 5) return VM_INVAL;
    if (addr > NG_ADDRESS_SPACE || length > NG_ADDRESS_SPACE - addr) return VM_NOMEM;
    size_t first = (size_t)(addr / NG_PAGE_SIZE);
    for (size_t i = first; i < first + ceil_pages(length); ++i)
        if (!g->pages[i].bytes) return VM_NOMEM;
    return 0;
}
