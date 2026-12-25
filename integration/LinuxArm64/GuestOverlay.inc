// SPDX-License-Identifier: GPL-3.0-or-later
// Included by GuestFS.c. Writable descendants of /tmp and /home live only
// in the guest session. Base-image entries remain read-only.
enum {
    OV_FILES = 512, OV_LIMIT = 64 * 1024 * 1024,
    OV_CREAT = 0x40, OV_EXCL = 0x80, OV_TRUNC = 0x200, OV_APPEND = 0x400
};

struct NGOverlayFile {
    NGOverlay *tree;
    int id, parent;
    uint32_t mode;
    size_t size, opens;
    NGPage *pages;
    uint8_t *snapshot;
    bool removed;
    char *path;
};

struct NGOverlay {
    size_t refs, allocated;
    NGOverlayFile *files[OV_FILES];
};

static NGOverlay *overlay_new(void) {
    NGOverlay *tree = calloc(1, sizeof *tree);
    if (tree) tree->refs = 1;
    return tree;
}

static void overlay_retain(NGOverlay *tree) { ++tree->refs; }

static size_t overlay_pages(size_t bytes) {
    return (bytes + NG_PAGE_SIZE - 1) / NG_PAGE_SIZE;
}

static void overlay_discard(NGOverlayFile *f) {
    size_t n = overlay_pages(f->size);
    for (size_t i = 0; i < n; ++i) ng_page_drop(&f->pages[i]);
    f->tree->allocated -= n * NG_PAGE_SIZE;
    f->tree->files[f->id - OVERLAY_BASE] = NULL;
    free(f->pages);
    free(f->snapshot);
    free(f->path);
    free(f);
}

static void overlay_drop(NGOverlay *tree) {
    if (!tree || --tree->refs) return;
    for (int i = 0; i < OV_FILES; ++i)
        if (tree->files[i]) overlay_discard(tree->files[i]);
    free(tree);
}

static void overlay_close(NGOverlayFile *f) {
    if (f && !--f->opens && f->removed) overlay_discard(f);
}

static NGOverlayFile *overlay_node(const NGGuest *g, int node) {
    const GuestFS *fs = g->fs;
    return fs->overlay->files[node - OVERLAY_BASE];
}

static NGRootEntry overlay_entry(const NGGuest *g, int node) {
    NGOverlayFile *f = overlay_node(g, node);
    return (NGRootEntry){f->path, NULL, f->size, f->mode, f->parent};
}

static int overlay_child(const NGGuest *g, int parent, int after) {
    const GuestFS *fs = g->fs;
    for (int i = after < OVERLAY_BASE ? 0 : after - OVERLAY_BASE + 1; i < OV_FILES; ++i) {
        NGOverlayFile *f = fs->overlay->files[i];
        if (f && !f->removed && f->parent == parent) return f->id;
    }
    return 0;
}

bool ng_fs_overlay(const NGGuest *g, uint32_t fd) {
    const GuestFS *fs = g->fs;
    return fs && fd < MAX_FDS && fs->fd[fd].node >= OVERLAY_BASE;
}

static int overlay_resize(NGOverlayFile *f, uint64_t size) {
    if (size > OV_LIMIT) return -27;
    size_t want = overlay_pages((size_t)size), have = overlay_pages(f->size);
    if (want > have) {
        if ((want - have) * NG_PAGE_SIZE > OV_LIMIT - f->tree->allocated) return -28;
        NGPage *p = realloc(f->pages, want * sizeof *p);
        if (!p) return -12;
        f->pages = p;
        for (size_t i = have; i < want; ++i) {
            if (!ng_page_create(&p[i], NG_R | NG_W, 0, true)) {
                while (i > have) ng_page_drop(&p[--i]);
                return -12;
            }
        }
    }
    if (size != f->size) {
        size_t start = size < f->size ? (size_t)size : f->size;
        if (start % NG_PAGE_SIZE) {
            NGPage *page = &f->pages[start / NG_PAGE_SIZE];
            memset(page->bytes + start % NG_PAGE_SIZE, 0, NG_PAGE_SIZE - start % NG_PAGE_SIZE);
            ng_page_modified(page);
        }
        for (size_t i = want; i < have; ++i) ng_page_drop(&f->pages[i]);
        f->tree->allocated = f->tree->allocated - have * NG_PAGE_SIZE + want * NG_PAGE_SIZE;
        f->size = (size_t)size;
        free(f->snapshot);
        f->snapshot = NULL;
    }
    return 0;
}

static void overlay_copy(NGOverlayFile *f, size_t off, uint8_t *data, size_t size, bool writing) {
    while (size) {
        NGPage *page = &f->pages[off / NG_PAGE_SIZE];
        size_t skip = off % NG_PAGE_SIZE;
        size_t n = size < NG_PAGE_SIZE - skip ? size : NG_PAGE_SIZE - skip;
        if (writing) {
            memcpy(page->bytes + skip, data, n);
            ng_page_modified(page);
        } else memcpy(data, page->bytes + skip, n);
        off += n;
        data += n;
        size -= n;
    }
}

static int overlay_snapshot(const NGGuest *g, int node, const uint8_t **data, size_t *size) {
    NGOverlayFile *f = overlay_node(g, node);
    if ((f->mode & 0170000) != FILE_MODE) return -19;
    if (f->size && !f->snapshot) {
        f->snapshot = malloc(f->size);
        if (!f->snapshot) return -12;
    }
    overlay_copy(f, 0, f->snapshot, f->size, false);
    *size = f->size;
    *data = f->snapshot;
    return 0;
}

int ng_overlay_mmap(NGGuest *g, uint32_t fd, size_t offset, NGPage *page, bool *writable) {
    if (!ng_fs_overlay(g, fd)) return -19;
    const GuestFS *fs = g->fs;
    const File *file = &fs->fd[fd];
    NGOverlayFile *f = file->position->overlay_file;
    if ((file->flags & F_PATH) || (file->flags & 3) == 1) return -13;
    if ((f->mode & 0170000) != FILE_MODE) return -19;
    if (offset % NG_PAGE_SIZE) return -22;
    *writable = (file->flags & 3) == 2;
    if (offset >= f->size) return -6;
    return ng_page_clone(page, &f->pages[offset / NG_PAGE_SIZE]) ? 0 : -12;
}

static int overlay_lookup(const NGOverlay *tree, const char *name) {
    for (int i = 0; i < OV_FILES; ++i) {
        const NGOverlayFile *f = tree->files[i];
        if (f && !f->removed && !strcmp(f->path, name)) return f->id;
    }
    return -2;
}

static bool overlay_root(const char *name) {
    return !strcmp(name, "/tmp") || !strcmp(name, "/home");
}

static bool overlay_inside(const char *name) {
    return !strncmp(name, "/tmp/", 5) || !strncmp(name, "/home/", 6);
}

static bool overlay_requires_dir(const char *path) {
    size_t n = strlen(path);
    return n && (path[n-1] == '/' || !strcmp(path, ".") || (n > 1 && !strcmp(path+n-2, "/.")));
}

// Resolve relative names from the guest directory. Reject parent traversal
// on creation; read-only image lookup still uses the original resolver.
static int overlay_name(const NGGuest *g, int dir, uint64_t addr, char *out) {
    const GuestFS *fs = g->fs;
    char path[MAX_PATH_BYTES];
    int err = copy_path(g, addr, path);
    if (err) return err;
    if (!path[0]) return -2;
    size_t n = 0;
    if (path[0] != '/') {
        if (dir != AT_CWD && !ng_fs_open(g, (uint32_t)dir)) return -9;
        int node = dir == AT_CWD ? fs->cwd : fs->fd[dir].node;
        if (!is_dir(g, node)) return -20;
        const char *base = entry(g, node).path;
        n = strlen(base);
        if (n == 1) n = 0;
        memcpy(out, base, n);
    }
    for (const char *s = path; *s;) {
        while (*s == '/') ++s;
        if (!*s) break;
        size_t len = strcspn(s, "/");
        if (len == 2 && !memcmp(s, "..", 2)) return -30;
        if (len != 1 || *s != '.') {
            if (len > 255 || n + len + 2 > MAX_PATH_BYTES) return -36;
            out[n++] = '/';
            memcpy(out + n, s, len);
            n += len;
        }
        s += len;
    }
    out[n] = 0;
    if (strchr(out, '\\')) return -22;
    return overlay_inside(out) || overlay_root(out) ? 0 : -30;
}

static int resolve(const NGGuest *g, int dirfd, uint64_t addr, unsigned flags) {
    int node = resolve_base(g, dirfd, addr, flags);
    if (node != -2) return node;
    char path[MAX_PATH_BYTES];
    if (overlay_name(g, dirfd, addr, path)) return node;
    const GuestFS *fs = g->fs;
    int id = overlay_lookup(fs->overlay, path);
    if (id >= 0 && !is_dir(g, id)) {
        char raw[MAX_PATH_BYTES];
        if (!copy_path(g, addr, raw) && overlay_requires_dir(raw)) return -20;
    }
    return id;
}

static int overlay_insert(NGOverlay *tree, const char *path, int parent, uint32_t mode) {
    int i = 0;
    while (i < OV_FILES && tree->files[i]) ++i;
    if (i == OV_FILES) return -28;
    NGOverlayFile *f = calloc(1, sizeof *f);
    if (!f) return -12;
    f->path = malloc(strlen(path) + 1);
    if (!f->path) { free(f); return -12; }
    f->tree = tree;
    f->parent = parent;
    f->id = OVERLAY_BASE + i;
    f->mode = mode;
    memcpy(f->path, path, strlen(path) + 1);
    tree->files[i] = f;
    return f->id;
}

static int overlay_parent(const NGGuest *g, NGOverlay *tree, char *path) {
    if (!overlay_inside(path)) return -30;
    char *slash = strrchr(path, '/');
    *slash = 0;
    int parent = overlay_lookup(tree, path);
    if (parent < 0 && g->root) {
        int base = ng_root_resolve(g->root, 0, path, false);
        if (base >= 0) {
            // Do not let a base-image symlink redirect a writable subtree.
            const NGRootEntry *dir = ng_root_entry(g->root, base);
            if (strcmp(dir->path, path)) { *slash = '/'; return -30; }
            parent = NODE_COUNT + base;
        }
    }
    if (parent < 0 && overlay_root(path)) {
        if (!g->root) parent = !strcmp(path, "/tmp") ? TMP : HOME;
        else parent = overlay_insert(tree, path, NODE_COUNT, DIRECTORY | 0700);
    }
    *slash = '/';
    if (parent < 0) return parent;
    uint32_t m = parent >= OVERLAY_BASE ? tree->files[parent - OVERLAY_BASE]->mode :
                                           entry(g, parent).mode;
    return (m & 0170000) == DIRECTORY ? parent : -20;
}

static int overlay_add(const NGGuest *g, NGOverlay *tree, char *path, uint32_t mode) {
    int parent = NODE_COUNT;
    if (!overlay_root(path)) {
        parent = overlay_parent(g, tree, path);
        if (parent < 0) return parent;
    } else if (!g->root || (mode & 0170000) != DIRECTORY) return -30;
    if (g->root && ng_root_resolve(g->root, 0, path, false) >= 0) return -17;
    if (overlay_lookup(tree, path) >= 0) return -17;
    return overlay_insert(tree, path, parent, mode);
}

static int overlay_mkdir(NGGuest *g, int dir, uint64_t addr, uint32_t mode) {
    GuestFS *fs = g->fs;
    char path[MAX_PATH_BYTES];
    int err = overlay_name(g, dir, addr, path);
    if (err) return err;
    int id = overlay_add(g, fs->overlay, path, DIRECTORY | (mode & 0777));
    return id < 0 ? id : 0;
}

static int overlay_unlink(NGGuest *g, int dir, uint64_t addr, uint32_t flags) {
    if (flags & ~0x200u) return -22;
    int id = resolve(g, dir, addr, AT_NOFOLLOW);
    if (id < OVERLAY_BASE) return id < 0 ? id : -30;
    NGOverlayFile *f = overlay_node(g, id);
    if (is_dir(g, id)) {
        if (!(flags & 0x200)) return -21;
        if (overlay_child(g, id, 0)) return -39;
        if (f->opens || f->tree->refs > 1 || ((GuestFS *)g->fs)->cwd == id) return -16;
    } else if (flags) return -20;
    f->removed = true;
    if (!f->opens) overlay_discard(f);
    return 0;
}

static int overlay_rename(NGGuest *g, unsigned flags) {
    if (flags & ~1u) return -22; // RENAME_NOREPLACE only
    int source = resolve(g, (int)g->x[0], g->x[1], AT_NOFOLLOW);
    if (source < OVERLAY_BASE) return source < 0 ? source : -30;
    if (is_dir(g, source)) return -95;
    int dir = (int)g->x[2];
    uint64_t addr = g->x[3];
    int dest = resolve(g, dir, addr, AT_NOFOLLOW);
    if (dest >= 0) {
        if (flags) return -17;
        if (source == dest) return 0;
        if (dest < OVERLAY_BASE) return -30;
        if (is_dir(g, dest)) return -21;
    } else if (dest != -2) return dest;
    char path[MAX_PATH_BYTES];
    int err = copy_path(g, addr, path);
    if (err) return err;
    if (overlay_requires_dir(path)) return -20;
    err = overlay_name(g, dir, addr, path);
    if (err) return err;
    NGOverlayFile *f = overlay_node(g, source);
    char *name = malloc(strlen(path) + 1);
    if (!name) return -12;
    int parent = overlay_parent(g, f->tree, path);
    if (parent < 0) { free(name); return parent; }
    memcpy(name, path, strlen(path) + 1);
    // Open descriptions retain the replaced inode after the name moves.
    if (dest >= OVERLAY_BASE) {
        NGOverlayFile *old = overlay_node(g, dest);
        old->removed = true;
        if (!old->opens) overlay_discard(old);
    }
    free(f->path);
    f->path = name;
    f->parent = parent;
    return 0;
}

static int overlay_open(NGGuest *g, int dir, uint64_t addr, uint32_t flags, int id) {
    GuestFS *fs = g->fs;
    int fd = 0;
    while (fd < MAX_FDS && fs->fd[fd].node >= 0) ++fd;
    if (fd == MAX_FDS) return -24;
    if ((flags & 3) == 3) return -22;
    if (id >= 0) {
        if ((flags & OV_CREAT) && (flags & OV_EXCL)) return -17;
        if ((flags & F_DIR) && !is_dir(g, id)) return -20;
        if (is_dir(g, id) && (flags & (3 | OV_TRUNC))) return -21;
    } else if (flags & F_DIR) return -22;
    Position *pos = calloc(1, sizeof *pos);
    if (!pos) return -12;
    if (id < 0) {
        char path[MAX_PATH_BYTES];
        id = copy_path(g, addr, path);
        if (!id && overlay_requires_dir(path)) id = -20;
        if (!id) id = overlay_name(g, dir, addr, path);
        if (!id) id = overlay_add(g, fs->overlay, path, FILE_MODE | (g->x[3] & 0777));
        if (id < 0) { free(pos); return id; }
    }
    NGOverlayFile *f = overlay_node(g, id);
    if ((flags & OV_TRUNC) && !(flags & F_PATH)) overlay_resize(f, 0);
    ++f->opens;
    pos->references = 1;
    pos->overlay_file = f;
    fs->fd[fd] = (File){id, flags & ~(OV_CREAT | OV_TRUNC | OV_EXCL), pos, 0};
    return fd;
}

static int overlay_truncate(File *file, uint64_t size) {
    if (!file) return -9;
    if (file->node < OVERLAY_BASE) return -30;
    if ((file->flags & F_PATH) || !(file->flags & 3)) return -9;
    if (size > INT64_MAX) return -22;
    return overlay_resize(file->position->overlay_file, size);
}

static int64_t overlay_rw(NGGuest *g, File *file, uint64_t addr, uint64_t size,
                          uint64_t off, bool write, bool advance) {
    NGOverlayFile *f = file->position->overlay_file;
    unsigned access = file->flags & 3;
    if ((file->flags & F_PATH) || (write ? access == 0 : access == 1)) return -9;
    if ((f->mode & 0170000) == DIRECTORY) return -21;
    if (off > INT64_MAX) return -22;
    if (!size) return 0;
    if (write) {
        if (file->flags & OV_APPEND) off = f->size;
        if (off > OV_LIMIT || size > OV_LIMIT - off) return -27;
    } else {
        if (off >= f->size) return 0;
        if (size > f->size - off) size = f->size - off;
    }
    if (!ng_accessible(g, addr, (size_t)size, write ? NG_R : NG_W)) return -14;
    uint8_t *tmp = malloc((size_t)size);
    if (!tmp) return -12;
    int err = 0;
    if (write) {
        if (!ng_read(g, addr, tmp, (size_t)size, NG_R)) err = -14;
        if (!err && off + size > f->size) err = overlay_resize(f, off + size);
        if (!err) overlay_copy(f, (size_t)off, tmp, (size_t)size, true);
    } else {
        overlay_copy(f, (size_t)off, tmp, (size_t)size, false);
        if (!ng_write(g, addr, tmp, (size_t)size)) err = -14;
    }
    free(tmp);
    if (err) return err;
    if (advance) file->position->offset = (int64_t)(off + size);
    return (int64_t)size;
}

static int64_t overlay_io(NGGuest *g, File *file, uint32_t nr) {
    bool writing = nr == 64 || nr == 66 || nr == 68;
    if (nr != 65 && nr != 66) {
        bool advance = nr != 67 && nr != 68;
        uint64_t offset = advance ? (uint64_t)file->position->offset : g->x[3];
        return overlay_rw(g, file, g->x[1], g->x[2], offset, writing, advance);
    }
    if (g->x[2] > 1024) return -22;
    int64_t total = 0;
    for (size_t i = 0; i < g->x[2]; ++i) {
        uint64_t iov[2];
        if (!ng_read(g, g->x[1] + i * sizeof iov, iov, sizeof iov, NG_R))
            return total ? total : -14;
        int64_t n = overlay_rw(g, file, iov[0], iov[1], (uint64_t)file->position->offset, writing, true);
        if (n < 0) return total ? total : n;
        total += n;
        if ((uint64_t)n < iov[1]) break;
    }
    return total;
}

// Little-endian NGOV0001 snapshots contain only this session's private entries.
// Parent directories sort before their children even after inode slot reuse.
static int overlay_compare(const void *a, const void *b) {
    const NGOverlayFile *const *x = a, *const *y = b;
    return strcmp((*x)->path, (*y)->path);
}

int ng_overlay_export(const NGGuest *g, uint8_t **out, size_t *size) {
    if (!g || !out || !size) return -22;
    const GuestFS *fs = g->fs;
    const NGOverlay *tree = fs ? fs->overlay : NULL;
    NGOverlayFile *files[OV_FILES];
    size_t count = 0, len = 12;
    for (int i = 0; tree && i < OV_FILES; ++i) {
        NGOverlayFile *f = tree->files[i];
        if (!f || f->removed) continue;
        len += 12 + strlen(f->path) + f->size;
        files[count++] = f;
    }
    qsort(files, count, sizeof *files, overlay_compare);
    uint8_t *bytes = malloc(len);
    if (!bytes) return -12;
    memcpy(bytes, "NGOV0001", 8);
    uint32_t entries = (uint32_t)count;
    memcpy(bytes + 8, &entries, 4);
    size_t cursor = 12;
    for (size_t i = 0; i < count; ++i) {
        NGOverlayFile *f = files[i];
        uint32_t n = (uint32_t)strlen(f->path);
        const uint32_t record[] = {n, f->mode, (uint32_t)f->size};
        memcpy(bytes + cursor, record, 12);
        cursor += 12;
        memcpy(bytes + cursor, f->path, n);
        cursor += n;
        overlay_copy(f, 0, bytes + cursor, f->size, false);
        cursor += f->size;
    }
    *out = bytes;
    *size = len;
    return 0;
}

static bool overlay_valid_path(const char *path) {
    if ((!overlay_inside(path) && !overlay_root(path)) || strchr(path, '\\')) return false;
    for (const char *s = path + 1; ; ) {
        size_t n = strcspn(s, "/");
        if (!n || n > 255 || (n == 1 && *s == '.') || (n == 2 && !memcmp(s, "..", 2)))
            return false;
        if (!s[n]) return true;
        s += n + 1;
    }
}

int ng_overlay_import(NGGuest *g, const uint8_t *bytes, size_t size) {
    if (!g || !bytes || size < 12 || memcmp(bytes, "NGOV0001", 8)) return -22;
    uint32_t count;
    memcpy(&count, bytes + 8, 4);
    if (count > OV_FILES) return -22;
    GuestFS *fs = ensure_guest_fs(g);
    if (!fs) return -12;
    if (fs->overlay->refs != 1 || fs->cwd >= OVERLAY_BASE) return -16;
    for (int i = 0; i < OV_FILES; ++i)
        if (fs->overlay->files[i] && fs->overlay->files[i]->opens) return -16;
    NGOverlay *tree = overlay_new();
    if (!tree) return -12;
    int error = -22;
    size_t cursor = 12;
    for (uint32_t i = 0; i < count; ++i) {
        uint32_t record[3];
        if (size - cursor < sizeof record) goto fail;
        memcpy(record, bytes + cursor, sizeof record);
        cursor += sizeof record;
        uint32_t len = record[0], mode = record[1], n = record[2];
        if (len >= MAX_PATH_BYTES || len > size - cursor ||
            memchr(bytes + cursor, 0, len) || n > size - cursor - len) goto fail;
        if ((mode & ~0777u) != FILE_MODE && ((mode & ~0777u) != DIRECTORY || n)) goto fail;
        char path[MAX_PATH_BYTES];
        memcpy(path, bytes + cursor, len);
        path[len] = 0;
        cursor += len;
        if (!overlay_valid_path(path)) goto fail;
        int id = overlay_add(g, tree, path, mode);
        if (id < 0) { error = id; goto fail; }
        NGOverlayFile *item = tree->files[id - OVERLAY_BASE];
        int ret = overlay_resize(item, n);
        if (ret) { error = ret; goto fail; }
        overlay_copy(item, 0, (uint8_t *)(bytes + cursor), n, true);
        cursor += n;
    }
    if (cursor != size) goto fail;
    overlay_drop(fs->overlay);
    fs->overlay = tree;
    return 0;
fail:
    overlay_drop(tree);
    return error;
}
