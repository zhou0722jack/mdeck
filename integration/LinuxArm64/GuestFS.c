// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include "RootImage.h"
#include <limits.h>
#include <stdlib.h>
#include <string.h>

// Linux arm64 ABI constants. Paths and descriptors never leave the guest.
enum {
    AT_CWD = -100, AT_NOFOLLOW = 0x100, AT_EMPTY = 0x1000,
    F_DIR = 0x4000, F_NOFOLLOW = 0x8000, F_CLOEXEC = 0x80000, F_PATH = 0x200000,
    DIRECTORY = 0040000, FILE_MODE = 0100000, LINK = 0120000, CHAR_DEV = 0020000,
    MAX_FDS = 64, MAX_PATH_BYTES = 4096
};

enum {
    ROOT, BIN, DEV, ETC, HOME, LIB, PROC, TMP, USR, USR_BIN, USR_LIB, SELF,
    EXE, NULL_DEV, OS_RELEASE, CONSOLE, NODE_COUNT
};

static const struct {
    int parent;
    const char *path;
    unsigned mode;
    const char *content;
} nodes[NODE_COUNT] = {
    [ROOT] = { ROOT, "/", DIRECTORY | 0555, NULL },
    [BIN] = { ROOT, "/bin", DIRECTORY | 0555, NULL },
    [DEV] = { ROOT, "/dev", DIRECTORY | 0555, NULL },
    [ETC] = { ROOT, "/etc", DIRECTORY | 0555, NULL },
    [HOME] = { ROOT, "/home", DIRECTORY | 0555, NULL },
    [LIB] = { ROOT, "/lib", DIRECTORY | 0555, NULL },
    [PROC] = { ROOT, "/proc", DIRECTORY | 0555, NULL },
    [TMP] = { ROOT, "/tmp", DIRECTORY | 0555, NULL },
    [USR] = { ROOT, "/usr", DIRECTORY | 0555, NULL },
    [USR_BIN] = { USR, "/usr/bin", DIRECTORY | 0555, NULL },
    [USR_LIB] = { USR, "/usr/lib", DIRECTORY | 0555, NULL },
    [SELF] = { PROC, "/proc/self", DIRECTORY | 0555, NULL },
    [EXE] = { SELF, "/proc/self/exe", LINK | 0777, NULL },
    [NULL_DEV] = { DEV, "/dev/null", CHAR_DEV | 0444, "" },
    [OS_RELEASE] = { ETC, "/etc/os-release", FILE_MODE | 0444,
        "NAME=\"NativeGuest\"\nID=nativeguest\nPRETTY_NAME=\"NativeGuest ARM64\"\n" },
    [CONSOLE] = { -1, NULL, CHAR_DEV | 0600, "" }
};

typedef struct {
    int64_t offset;
    size_t references;
} Position;

typedef struct {
    int node;
    uint32_t flags;
    Position *position;
    uint8_t stream;
} File;

typedef struct {
    int cwd;
    File fd[MAX_FDS];
} GuestFS;

bool ng_fs_open(const NGGuest *g, uint32_t fd) {
    const GuestFS *fs = g->fs;
    return fs ? fd < MAX_FDS && fs->fd[fd].node >= 0 : fd < 3;
}

unsigned ng_fs_output(const NGGuest *g, uint32_t fd) {
    const GuestFS *fs = g->fs;
    if (!fs) return fd < 3 ? fd : 0;
    return fd < MAX_FDS ? fs->fd[fd].stream : 0;
}

static void close_file(File *file) {
    if (file->position && !--file->position->references) free(file->position);
    *file = (File){ .node = -1 };
}

void ng_fs_exec(NGGuest *g) {
    GuestFS *fs = g->fs;
    if (!fs) return;
    for (int i = 0; i < MAX_FDS; ++i)
        if (fs->fd[i].flags & F_CLOEXEC) close_file(&fs->fd[i]);
}

bool ng_fs_copy(NGGuest *dst, const NGGuest *src) {
    if (dst->fs) return false;
    const GuestFS *from = src->fs;
    if (!from) return true;
    GuestFS *to = malloc(sizeof *to);
    if (!to) return false;
    *to = *from;
    // A fork gets independent descriptor flags and cwd, but shares open file offsets.
    for (int i = 0; i < MAX_FDS; ++i)
        if (to->fd[i].position) ++to->fd[i].position->references;
    dst->fs = to;
    return true;
}

void ng_fs_destroy(NGGuest *g) {
    GuestFS *fs = g->fs;
    if (fs)
        for (int i = 0; i < MAX_FDS; ++i) close_file(&fs->fd[i]);
    free(g->fs);
    g->fs = NULL;
}

// Image nodes start above the synthetic range, keeping console and /proc/self/exe special.
static NGRootEntry entry(const NGGuest *g, int node) {
    if (node >= NODE_COUNT) {
        NGRootEntry e = *ng_root_entry(g->root, node - NODE_COUNT);
        e.parent += NODE_COUNT;
        return e;
    }
    const char *data = nodes[node].content;
    return (NGRootEntry){nodes[node].path, (const uint8_t *)data, data ? strlen(data) : 0,
                         nodes[node].mode, nodes[node].parent};
}

static bool is_dir(const NGGuest *g, int node) {
    return (entry(g, node).mode & 0170000) == DIRECTORY;
}

static const char *leaf(const NGGuest *g, int node) {
    return strrchr(entry(g, node).path, '/') + 1;
}

int64_t ng_fs_bytes(const NGGuest *g, uint32_t fd, const uint8_t **data, size_t *size) {
    const GuestFS *fs = g->fs;
    if (!fs || !ng_fs_open(g, fd)) return -9;
    const File *file = &fs->fd[fd];
    if (file->flags & F_PATH) return -9;
    NGRootEntry e = entry(g, file->node);
    if ((e.mode & 0170000) != FILE_MODE) return -19;
    *data = e.data;
    *size = e.size;
    return 0;
}

static int copy_path(const NGGuest *g, uint64_t addr, char *path) {
    for (size_t i = 0; i < MAX_PATH_BYTES; ++i) {
        if (!ng_read(g, addr + i, path + i, 1, NG_R)) return -14;
        if (!path[i]) return 0;
    }
    return -36; // ENAMETOOLONG
}

int ng_fs_resolve_exec(const NGGuest *g, const char *path) {
    if (!g->root) return -2;
    const GuestFS *fs = g->fs;
    char target[MAX_PATH_BYTES];
    if (!strcmp(path, "/proc/self/exe")) {
        if (!g->exec_path) return -2;
        int err = copy_path(g, g->exec_path, target);
        if (err) return err;
        path = target;
    }
    return ng_root_resolve(g->root, fs ? fs->cwd - NODE_COUNT : 0, path, true);
}

static int resolve(const NGGuest *g, int dirfd, uint64_t addr, unsigned flags) {
    const GuestFS *fs = g->fs;
    char path[MAX_PATH_BYTES];
    int err = copy_path(g, addr, path);
    if (err) return err;
    if (!path[0] && !(flags & AT_EMPTY)) return -2;
    int node = g->root ? NODE_COUNT : ROOT;
    if (*path != '/') {
        if (dirfd == AT_CWD) node = fs->cwd;
        else if (ng_fs_open(g, (uint32_t)dirfd)) node = fs->fd[dirfd].node;
        else return -9;
    }
    if (!path[0]) return node;
    if (!is_dir(g, node)) return -20;
    if (g->root) {
        bool self = !strcmp(path, "/proc/self/exe");
        if (self && (flags & AT_NOFOLLOW)) return EXE;
        int id = self ? ng_fs_resolve_exec(g, path)
                      : ng_root_resolve(g->root, node - NODE_COUNT, path, !(flags & AT_NOFOLLOW));
        return id < 0 ? id : NODE_COUNT + id;
    }
    const char *p = path;
    while (*p) {
        if (!is_dir(g, node)) return -20;
        while (*p == '/') ++p;
        if (!*p) break;
        size_t len = strcspn(p, "/");
        if (len > 255) return -36;
        if (len == 2 && !memcmp(p, "..", 2)) node = nodes[node].parent;
        else if (!(len == 1 && *p == '.')) {
            int child = 1;
            for (; child < NODE_COUNT; ++child) {
                if (nodes[child].parent != node) continue;
                const char *name = leaf(g, child);
                if (strlen(name) == len && !memcmp(name, p, len)) break;
            }
            if (child == NODE_COUNT) return -2;
            node = child;
        }
        p += len;
    }
    // AT_EXECFN identifies the process but its binary is not in this tree.
    if (node == EXE && !(flags & AT_NOFOLLOW)) return -2;
    return node;
}

static int64_t open_file(NGGuest *g, int dirfd, uint64_t path, uint32_t flags) {
    GuestFS *fs = g->fs;
    if (!(flags & F_PATH) && (flags & (3 | 0x40 | 0x200))) return -30; // EROFS
    int node = resolve(g, dirfd, path, flags & F_NOFOLLOW ? AT_NOFOLLOW : 0);
    if (node < 0) return node;
    if ((entry(g, node).mode & 0170000) == LINK && !(flags & F_PATH)) return -40;
    if ((flags & F_DIR) && !is_dir(g, node)) return -20;
    for (int i = 0; i < MAX_FDS; ++i) {
        if (fs->fd[i].node < 0) {
            Position *pos = calloc(1, sizeof *pos);
            if (!pos) return -12;
            pos->references = 1;
            fs->fd[i] = (File){node, flags, pos, 0};
            return i;
        }
    }
    return -24;
}

static int64_t read_file(NGGuest *g, File *file, uint64_t dst, uint64_t bytes,
                         int64_t offset, bool advance) {
    if ((file->flags & (F_PATH | 3)) != 0) return -9;
    NGRootEntry e = entry(g, file->node);
    if ((e.mode & 0170000) == DIRECTORY) return -21;
    if (offset < 0) return -22;
    const uint8_t *data = e.data;
    size_t length = e.size;
    if ((uint64_t)offset >= length || !bytes) return 0;
    size_t count = length - (size_t)offset;
    if (bytes < count) count = (size_t)bytes;
    if (!ng_write(g, dst, data + offset, count)) return -14;
    if (advance) file->position->offset += (int64_t)count;
    return (int64_t)count;
}

static int64_t seek_file(NGGuest *g, File *file, int64_t offset, int whence) {
    if (file->flags & F_PATH) return -9;
    if (file->node == CONSOLE) return -29;
    int64_t base = 0;
    if (whence == 1) base = file->position->offset;
    else if (whence == 2 && !is_dir(g, file->node))
        base = (int64_t)entry(g, file->node).size;
    else if (whence != 0) return -22;
    if (offset < -base || offset > INT64_MAX - base) return -22;
    file->position->offset = base + offset;
    return file->position->offset;
}

static void put(uint8_t *dst, uint64_t value, size_t size) {
    for (size_t i = 0; i < size; ++i) dst[i] = (uint8_t)(value >> (i * 8));
}

static int next_child(const NGGuest *g, int node, int after) {
    if (node >= NODE_COUNT) {
        int child = ng_root_child(g->root, node - NODE_COUNT, after);
        return child > 0 ? NODE_COUNT + child : child;
    }
    if (after >= NODE_COUNT) return 0;
    for (int i = after + 1; i < NODE_COUNT; ++i)
        if (nodes[i].parent == node) return i;
    return 0;
}

static int64_t list_dir(NGGuest *g, File *dir, uint64_t dst, uint32_t bytes) {
    if (dir->flags & F_PATH) return -9;
    if (!is_dir(g, dir->node)) return -20;
    uint32_t used = 0;
    while (dir->position->offset <= INT_MAX) {
        int64_t i = dir->position->offset;
        int node = i == 0 ? dir->node : i == 1 ? entry(g, dir->node).parent :
                   next_child(g, dir->node, (int)i - 2);
        if (i >= 2 && node <= 0) return used ? (int64_t)used : node;
        const char *name = i == 0 ? "." : i == 1 ? ".." : leaf(g, node);
        int64_t next = i < 2 ? i + 1 : 2 + node - (g->root ? NODE_COUNT : 0);
        uint8_t buf[280] = {0};
        size_t length = strlen(name);
        if (length > 255) return -36;
        uint32_t record = (uint32_t)((19 + length + 1 + 7) & ~(size_t)7);
        if (record > bytes - used) return used ? (int64_t)used : -22;
        put(buf, node + 1, 8);
        put(buf + 8, next, 8);
        put(buf + 16, record, 2);
        buf[18] = (uint8_t)(entry(g, node).mode >> 12);
        memcpy(buf + 19, name, length);
        if (!ng_write(g, dst + used, buf, record)) return used ? (int64_t)used : -14;
        dir->position->offset = next;
        used += record;
    }
    return used;
}

// The arm64 Linux stat and statx layouts differ from Darwin and Windows.
static int metadata(NGGuest *g, int node, uint64_t dst, bool extended) {
    if (node < 0) return node;
    uint8_t buf[256] = {0};
    NGRootEntry e = entry(g, node);
    uint64_t size = e.size;
    unsigned links = 1;
    if (is_dir(g, node)) {
        ++links;
        int child = next_child(g, node, 0);
        while (child > 0) {
            if (is_dir(g, child)) ++links;
            child = next_child(g, node, child - (g->root ? NODE_COUNT : 0));
        }
    }
    if (extended) {
        put(buf, 0x7ff, 4);
        put(buf + 4, NG_PAGE_SIZE, 4);
        put(buf + 16, links, 4);
        put(buf + 28, e.mode, 2);
        put(buf + 32, node + 1, 8);
        put(buf + 40, size, 8);
        put(buf + 48, (size + 511) / 512, 8);
        put(buf + 140, 1, 4);
    } else {
        put(buf, 1, 8);
        put(buf + 8, node + 1, 8);
        put(buf + 16, e.mode, 4);
        put(buf + 20, links, 4);
        put(buf + 48, size, 8);
        put(buf + 56, NG_PAGE_SIZE, 4);
        put(buf + 64, (size + 511) / 512, 8);
    }
    return ng_write(g, dst, buf, extended ? 256 : 128) ? 0 : -14;
}

static int64_t read_link(NGGuest *g, int dirfd, uint64_t path, uint64_t dst, int size) {
    if (size <= 0) return -22;
    int node = resolve(g, dirfd, path, AT_NOFOLLOW | AT_EMPTY);
    if (node < 0) return node;
    if (node != EXE) {
        NGRootEntry e = entry(g, node);
        if ((e.mode & 0170000) != LINK) return -22;
        size_t len = e.size < (size_t)size ? e.size : (size_t)size;
        return ng_write(g, dst, e.data, len) ? (int64_t)len : -14;
    }
    char target[MAX_PATH_BYTES] = "/bin/busybox";
    if (g->exec_path) {
        int err = copy_path(g, g->exec_path, target);
        if (err) return err;
    }
    size_t len = strlen(target);
    if (len > (size_t)size) len = (size_t)size;
    return ng_write(g, dst, target, len) ? (int64_t)len : -14;
}

static int duplicate(GuestFS *fs, int fd, int target, bool fixed, bool cloexec) {
    if (target < 0 || target >= MAX_FDS) return fixed ? -9 : -22;
    if (fixed) {
        if (fd == target) return -22;
        close_file(&fs->fd[target]);
    } else {
        while (target < MAX_FDS && fs->fd[target].node >= 0) ++target;
        if (target == MAX_FDS) return -24;
    }
    File *alias = &fs->fd[target];
    *alias = fs->fd[fd];
    if (alias->position) alias->position->references++;
    alias->flags = (alias->flags & ~F_CLOEXEC) | (cloexec ? F_CLOEXEC : 0);
    return target;
}

int64_t ng_fs_call(NGGuest *g, uint32_t nr) {
    GuestFS *fs = g->fs;
    if (!fs) {
        fs = calloc(1, sizeof *fs);
        if (!fs) return -12;
        fs->cwd = g->root ? NODE_COUNT : ROOT;
        for (int i = 0; i < MAX_FDS; ++i) fs->fd[i].node = i < 3 ? CONSOLE : -1;
        fs->fd[1].flags = fs->fd[2].flags = 1;
        fs->fd[1].stream = 1;
        fs->fd[2].stream = 2;
        g->fs = fs;
    }
    const uint64_t *x = g->x;
    int fd = (int32_t)x[0];
    File *file = ng_fs_open(g, (uint32_t)fd) ? &fs->fd[fd] : NULL;
    switch (nr) {
    case 17: { // getcwd
        const char *cwd = entry(g, fs->cwd).path;
        size_t size = strlen(cwd) + 1;
        if (x[1] < size) return -34;
        return ng_write(g, x[0], cwd, size) ? (int64_t)size : -14;
    }
    case 23: return file ? duplicate(fs, fd, 0, false, false) : -9;
    case 24: // dup3
        if (x[2] & ~(uint64_t)F_CLOEXEC) return -22;
        return file ? duplicate(fs, fd, (int)x[1], true, x[2] != 0) : -9;
    case 25: // fcntl
        if (!file) return -9;
        switch ((int)x[1]) {
        case 0: case 1030: return duplicate(fs, fd, (int)x[2], false, x[1] == 1030);
        case 1: return (file->flags & F_CLOEXEC) != 0;
        case 2:
            file->flags = (file->flags & ~F_CLOEXEC) | ((x[2] & 1) ? F_CLOEXEC : 0);
            return 0;
        case 3: return file->flags & ~F_CLOEXEC;
        default: return -22;
        }
    case 29: return file ? -25 : -9; // ioctl
    case 48: // faccessat
    case 439: { // faccessat2
        unsigned flags = nr == 48 ? 0 : (unsigned)x[3];
        if (flags & ~(AT_EMPTY | AT_NOFOLLOW | 0x200) || (unsigned)x[2] > 7) return -22;
        int node = resolve(g, fd, x[1], flags);
        if (node < 0) return node;
        if (x[2] & 2) return -30;
        return (x[2] & ~entry(g, node).mode & 7) ? -13 : 0;
    }
    case 49: // chdir
    case 50: { // fchdir
        int node = nr == 49 ? resolve(g, AT_CWD, x[0], 0) : file ? file->node : -9;
        if (node < 0) return node;
        if (!is_dir(g, node)) return -20;
        fs->cwd = node;
        return 0;
    }
    case 56: return open_file(g, fd, x[1], (uint32_t)x[2]);
    case 57:
        if (!file) return -9;
        close_file(file);
        return 0;
    case 61: return file ? list_dir(g, file, x[1], (uint32_t)x[2]) : -9;
    case 62: return file ? seek_file(g, file, (int64_t)x[1], (int)x[2]) : -9;
    case 63: return file ? read_file(g, file, x[1], x[2],
                                   file->position ? file->position->offset : 0, true) : -9;
    case 67: return file ? read_file(g, file, x[1], x[2], (int64_t)x[3], false) : -9;
    case 78: return read_link(g, fd, x[1], x[2], (int)x[3]);
    case 79: return metadata(g, resolve(g, fd, x[1], (unsigned)x[3]), x[2], false);
    case 80: return file ? metadata(g, file->node, x[1], false) : -9;
    case 291: return metadata(g, resolve(g, fd, x[1], (unsigned)x[2]), x[4], true);
    default: return -38;
    }
}
