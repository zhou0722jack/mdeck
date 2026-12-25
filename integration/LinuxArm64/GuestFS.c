// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include "RootImage.h"
#include "GuestOverlay.h"
#include "GuestNetwork.h"
#include <limits.h>
#include <stdlib.h>
#include <string.h>

// Linux arm64 ABI constants. Paths and descriptors never leave the guest.
enum {
    AT_CWD = -100, AT_NOFOLLOW = 0x100, AT_EMPTY = 0x1000,
    F_NONBLOCK = 0x800, F_DIR = 0x4000, F_NOFOLLOW = 0x8000, F_CLOEXEC = 0x80000, F_PATH = 0x200000,
    DIRECTORY = 0040000, FILE_MODE = 0100000, LINK = 0120000, CHAR_DEV = 0020000,
    MAX_FDS = 64, MAX_PATH_BYTES = 4096
};

enum {
    ROOT, BIN, DEV, ETC, HOME, LIB, PROC, TMP, USR, USR_BIN, USR_LIB, SELF,
    EXE, NULL_DEV, OS_RELEASE, CONSOLE, PIPE_NODE, SOCKET_NODE, EPOLL_NODE, NODE_COUNT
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
    [CONSOLE] = { -1, NULL, CHAR_DEV | 0600, "" },
    [PIPE_NODE] = { -1, NULL, 0010000 | 0600, "" },
    [SOCKET_NODE] = { -1, NULL, 0140000 | 0600, "" },
    [EPOLL_NODE] = { -1, NULL, 0600, "" }
};

// One bounded receive queue per endpoint. A pipe uses only queue 0.
typedef struct {
    uint8_t data[4096];
    size_t used;
    bool read_closed, write_closed, released;
    struct NGDelivery *rights;
} Endpoint;

typedef struct {
    Endpoint end[2];
} Channel;

typedef struct NGOverlay NGOverlay;
typedef struct NGOverlayFile NGOverlayFile;
static void overlay_drop(NGOverlay *overlay);
static void overlay_close(NGOverlayFile *item);
static NGRootEntry overlay_entry(const NGGuest *g, int node);
static int overlay_snapshot(const NGGuest *g, int node, const uint8_t **data, size_t *size);
static void overlay_retain(NGOverlay *overlay);
static NGOverlay *overlay_new(void);
enum { OVERLAY_BASE = 1 << 20 };

// Open file description shared by fork and dup. CLOEXEC stays on File.
typedef struct {
    int64_t offset;
    NGOverlayFile *overlay_file;
    struct NGUnixState *local;
    struct NGEpoll *epoll;
    struct NGWatch *watchers;
    NGNetwork *net;
    size_t references;
    Channel *channel;
    unsigned side;
    bool nonblock;
} Position;

typedef struct {
    int node;
    uint32_t flags;
    Position *position;
    uint8_t stream;
} File;

typedef struct {
    int cwd;
    NGOverlay *overlay;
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

bool ng_fs_ipc(const NGGuest *g, uint32_t fd) {
    const GuestFS *fs = g->fs;
    return fs && fd < MAX_FDS && fs->fd[fd].position && fs->fd[fd].position->channel;
}

bool ng_fs_stream(const NGGuest *g, uint32_t fd) {
    const GuestFS *fs = g->fs;
    if (!fs || fd >= MAX_FDS) return false;
    int node = fs->fd[fd].node;
    return node == SOCKET_NODE || node == PIPE_NODE || node == EPOLL_NODE;
}

static void poll_release(Position *pos);
static void unix_destroy(Position *pos);
static void rights_consume(Endpoint *queue, size_t bytes);
static void close_file(File *file) {
    Position *pos = file->position;
    if (pos && !--pos->references) {
        poll_release(pos);
        unix_destroy(pos);
        if (pos->net) ng_net_close(pos->net);
        overlay_close(pos->overlay_file);
        if (pos->channel) {
            Endpoint *self = &pos->channel->end[pos->side];
            rights_consume(self, self->used);
            self->released = self->read_closed = self->write_closed = true;
            if (pos->channel->end[pos->side ^ 1].released) free(pos->channel);
        }
        free(pos);
    }
    *file = (File){ .node = -1 };
}

void ng_fs_exec(NGGuest *g) {
    GuestFS *fs = g->fs;
    if (!fs) return;
    for (int i = 0; i < MAX_FDS; ++i)
        if (fs->fd[i].flags & F_CLOEXEC) close_file(&fs->fd[i]);
}

static GuestFS *ensure_guest_fs(NGGuest *g) {
    GuestFS *fs = g->fs;
    if (fs) return fs;
    fs = calloc(1, sizeof *fs);
    if (!fs) return NULL;
    fs->overlay = overlay_new();
    if (!fs->overlay) { free(fs); return NULL; }
    fs->cwd = g->root ? NODE_COUNT : ROOT;
    for (int i = 0; i < MAX_FDS; ++i) fs->fd[i].node = i < 3 ? CONSOLE : -1;
    fs->fd[1].flags = fs->fd[2].flags = 1;
    fs->fd[1].stream = 1;
    fs->fd[2].stream = 2;
    g->fs = fs;
    return fs;
}

bool ng_fs_copy(NGGuest *dst, NGGuest *src) {
    if (dst->fs) return false;
    const GuestFS *from = ensure_guest_fs(src);
    if (!from) return false;
    GuestFS *to = malloc(sizeof *to);
    if (!to) return false;
    *to = *from;
    overlay_retain(to->overlay);
    // Each descriptor retains the same description, including its IPC endpoint.
    for (int i = 0; i < MAX_FDS; ++i)
        if (to->fd[i].position) ++to->fd[i].position->references;
    dst->fs = to;
    return true;
}

void ng_fs_destroy(NGGuest *g) {
    GuestFS *fs = g->fs;
    if (fs)
        for (int i = 0; i < MAX_FDS; ++i) close_file(&fs->fd[i]);
    if (fs) overlay_drop(fs->overlay);
    free(g->fs);
    g->fs = NULL;
}

// Image nodes start above the synthetic range, keeping console and /proc/self/exe special.
static NGRootEntry entry(const NGGuest *g, int node) {
    if (node >= OVERLAY_BASE) return overlay_entry(g, node);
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
    if (file->node >= OVERLAY_BASE) return overlay_snapshot(g, file->node, data, size);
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

static int resolve_base(const NGGuest *g, int dirfd, uint64_t addr, unsigned flags) {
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
    if (node >= OVERLAY_BASE) return -2;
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

#include "GuestOverlay.inc"

static int64_t open_file(NGGuest *g, int dirfd, uint64_t path, uint32_t flags) {
    GuestFS *fs = g->fs;
    int node = resolve(g, dirfd, path, flags & F_NOFOLLOW ? AT_NOFOLLOW : 0);
    if (node >= OVERLAY_BASE || (node == -2 && (flags & 0x40) && !(flags & F_PATH)))
        return overlay_open(g, dirfd, path, flags, node);
    if (!(flags & F_PATH) && (flags & (3 | 0x40 | 0x200))) return -30; // EROFS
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
    if (file->node == CONSOLE || file->node == PIPE_NODE ||
        file->node == SOCKET_NODE || file->node == EPOLL_NODE) return -29;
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

static int base_child(const NGGuest *g, int node, int after) {
    if (node >= NODE_COUNT) {
        int child = ng_root_child(g->root, node - NODE_COUNT, after);
        return child > 0 ? NODE_COUNT + child : child;
    }
    if (after >= NODE_COUNT) return 0;
    for (int i = after + 1; i < NODE_COUNT; ++i)
        if (nodes[i].parent == node) return i;
    return 0;
}

static int next_child(const NGGuest *g, int node, int after) {
    int last = after ? after + (g->root ? NODE_COUNT : 0) : 0;
    if (node < OVERLAY_BASE && last < OVERLAY_BASE) {
        int child = base_child(g, node, after);
        if (child) return child;
    }
    return overlay_child(g, node, last);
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

static int make_pair(NGGuest *g, bool socket) {
    GuestFS *fs = g->fs;
    const uint64_t *x = g->x;
    unsigned flags = (uint32_t)x[1];
    if (socket) {
        if ((uint32_t)x[0] != 1) return -97; // AF_UNIX
        if ((flags & 0xf) != 1) return -94; // SOCK_STREAM
        if ((uint32_t)x[2]) return -93;
        flags &= ~0xfu;
    }
    if (flags & ~(F_NONBLOCK | F_CLOEXEC)) return -22;

    int32_t fds[2];
    int n = 0;
    for (int i = 0; i < MAX_FDS && n < 2; ++i)
        if (fs->fd[i].node < 0) fds[n++] = i;
    if (n != 2) return -24;
    Channel *channel = calloc(1, sizeof *channel);
    if (!channel) return -12;
    Position *pos[2] = {calloc(1, sizeof(Position)), calloc(1, sizeof(Position))};
    if (!pos[0] || !pos[1] || !ng_write(g, x[socket ? 3 : 0], fds, sizeof fds)) {
        int error = (!pos[0] || !pos[1]) ? -12 : -14;
        free(pos[0]);
        free(pos[1]);
        free(channel);
        return error;
    }
    for (unsigned i = 0; i < 2; ++i) {
        *pos[i] = (Position){.references = 1, .channel = channel, .side = i,
                             .nonblock = (flags & F_NONBLOCK) != 0};
        fs->fd[fds[i]] = (File){socket ? SOCKET_NODE : PIPE_NODE,
                                (flags & F_CLOEXEC) | (socket ? 2 : i), pos[i], 0};
    }
    return 0;
}

typedef struct { uint64_t base, length; } GuestIOVec;

static int64_t transfer(NGGuest *g, File *file, bool writing, unsigned flags,
                        const GuestIOVec *iov, size_t count) {
    Position *pos = file->position;
    Endpoint *self = &pos->channel->end[pos->side];
    Endpoint *peer = &pos->channel->end[pos->side ^ 1];
    Endpoint *queue = writing ? peer : self;
    uint64_t requested = 0;
    for (size_t i = 0; i < count; ++i) {
        if (iov[i].length > INT64_MAX - requested) return -22;
        requested += iov[i].length;
    }
    if (!requested) return 0;

    size_t available = writing ? sizeof queue->data - queue->used : queue->used;
    if (writing && (self->write_closed || peer->read_closed)) return -32;
    if (!writing && !available && (self->read_closed || peer->write_closed)) return 0;
    // A pipe write up to PIPE_BUF is indivisible even when split over iovecs.
    bool atomic = writing && file->node == PIPE_NODE && requested <= sizeof queue->data;
    if (!available || (atomic && requested > available))
        return pos->nonblock || (flags & 0x40) ? -11 : NG_RETRY;

    size_t total = requested < available ? (size_t)requested : available;
    // A bad later vector must not change guest memory or consume queued data.
    size_t used = 0;
    for (size_t i = 0; i < count && used < total; ++i) {
        size_t len = iov[i].length < total - used ? (size_t)iov[i].length : total - used;
        if (len && !ng_accessible(g, iov[i].base, len, writing ? NG_R : NG_W)) return -14;
        used += len;
    }
    used = 0;
    for (size_t i = 0; i < count && used < total; ++i) {
        size_t len = iov[i].length < total - used ? (size_t)iov[i].length : total - used;
        if (!len) continue;
        if (writing) {
            if (!ng_read(g, iov[i].base, queue->data + queue->used + used, len, NG_R)) return -14;
        } else if (!ng_write(g, iov[i].base, queue->data + used, len)) return -14;
        used += len;
    }
    if (writing) queue->used += total;
    else if (!(flags & 2)) { // MSG_PEEK
        rights_consume(queue, total);
        queue->used -= total;
        memmove(queue->data, queue->data + total, queue->used);
    }
    return (int64_t)total;
}

static int64_t channel_io(NGGuest *g, File *file, uint32_t nr) {
    const uint64_t *x = g->x;
    bool writing = nr == 64 || nr == 66 || nr == 206;
    if (file->node == PIPE_NODE && file->position->side != (unsigned)writing) return -9;
    unsigned flags = 0;
    if (nr == 206 || nr == 207) {
        flags = (uint32_t)x[3];
        // Connected streams only, MSG_DONTWAIT plus MSG_NOSIGNAL or MSG_PEEK.
        if (flags & ~(0x40u | (writing ? 0x4000u : 2u))) return -95;
        if (x[4]) return -95;
    }
    if (nr != 65 && nr != 66) {
        GuestIOVec single = {x[1], x[2]};
        return transfer(g, file, writing, flags, &single, 1);
    }
    if (x[2] > 1024) return -22;
    if (!x[2]) return 0;
    size_t size = (size_t)x[2] * sizeof(GuestIOVec);
    GuestIOVec *iov = malloc(size);
    if (!iov) return -12;
    int64_t result = ng_read(g, x[1], iov, size, NG_R)
                   ? transfer(g, file, writing, 0, iov, (size_t)x[2]) : -14;
    free(iov);
    return result;
}

#include "GuestUnix.inc"
#include "GuestRights.inc"
#include "GuestPoll.inc"
#include "GuestNetwork.inc"

int64_t ng_fs_call(NGGuest *g, uint32_t nr) {
    GuestFS *fs = ensure_guest_fs(g);
    if (!fs) return -12;
    const uint64_t *x = g->x;
    int fd = (int32_t)x[0];
    File *file = ng_fs_open(g, (uint32_t)fd) ? &fs->fd[fd] : NULL;
    bool ipc = ng_fs_ipc(g, (uint32_t)fd);
    Position *pos = file ? file->position : NULL;
    if ((nr == 198 && (uint32_t)x[0] == 2) || (pos && pos->net && ng_net_handles(nr)))
        return net_call(g, fs, file, nr);
    if ((nr == 198 && (uint32_t)x[0] == 1) || (nr >= 200 && nr <= 205) || nr == 242)
        return ng_unix_call(g, nr);
    if (nr == 198) return -97;
    if ((nr >= 63 && nr <= 67) || nr == 206 || nr == 207 || (nr >= 210 && nr <= 212)) {
        if (pos && pos->local && !pos->channel) return -107;
        if (pos && pos->epoll) return -22;
    }
    switch (nr) {
    case 20: case 21: case 22: case 73: case 441: return poll_dispatch(g, nr);
    case 211: case 212: return rights_message(g, file, nr == 211);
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
        case 3: return (file->flags & ~F_CLOEXEC) |
                       ((pos && pos->nonblock) ? F_NONBLOCK : 0);
        case 4: // F_SETFL status flags belong to the open file description.
            if (!ipc && !(pos && (pos->net || pos->local))) return -22;
            file->position->nonblock = (x[2] & F_NONBLOCK) != 0;
            return 0;
        default: return -22;
        }
    case 29: // ioctl
        if (ipc && x[1] == 0x541b) { // FIONREAD
            Position *pos = file->position;
            unsigned side = file->node == PIPE_NODE ? 0 : pos->side;
            uint32_t size = (uint32_t)pos->channel->end[side].used;
            return ng_write(g, x[2], &size, sizeof size) ? 0 : -14;
        }
        return file ? -25 : -9;
    case 34: return overlay_mkdir(g, fd, x[1], (uint32_t)x[2]);
    case 35: {
        int result = unix_unlink(g, fd, x[1], (uint32_t)x[2]);
        return result == -2 ? overlay_unlink(g, fd, x[1], (uint32_t)x[2]) : result;
    }
    case 38: case 276: return overlay_rename(g, nr == 276 ? (unsigned)x[4] : 0);
    case 46: return overlay_truncate(file, x[1]);
    case 48: // faccessat
    case 439: { // faccessat2
        unsigned flags = nr == 48 ? 0 : (unsigned)x[3];
        if (flags & ~(AT_EMPTY | AT_NOFOLLOW | 0x200) || (unsigned)x[2] > 7) return -22;
        int node = resolve(g, fd, x[1], flags);
        if (node < 0) return node;
        if (node >= OVERLAY_BASE) return (x[2] & ~((entry(g, node).mode >> 6) & 7)) ? -13 : 0;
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
    case 59: case 199: return make_pair(g, nr == 199); // pipe2, socketpair
    case 61: return file ? list_dir(g, file, x[1], (uint32_t)x[2]) : -9;
    case 62: return file ? seek_file(g, file, (int64_t)x[1], (int)x[2]) : -9;
    case 63: case 64: case 65: case 66:
        if (!file) return -9;
        if (file->node >= OVERLAY_BASE) return overlay_io(g, file, nr);
        if (ipc) return channel_io(g, file, nr);
        if (nr != 63) return nr == 65 ? -38 : -9;
        return read_file(g, file, x[1], x[2], file->position ? file->position->offset : 0, true);
    case 68:
        if (!file) return -9;
        return file->node >= OVERLAY_BASE ? overlay_io(g, file, nr) : ipc ? -29 : -9;
    case 67:
        if (file && file->node >= OVERLAY_BASE) return overlay_io(g, file, nr);
        if (ipc) return -29;
        return file ? read_file(g, file, x[1], x[2], (int64_t)x[3], false) : -9;
    case 78: return read_link(g, fd, x[1], x[2], (int)x[3]);
    case 79: return metadata(g, resolve(g, fd, x[1], (unsigned)x[3]), x[2], false);
    case 80: return file ? metadata(g, file->node, x[1], false) : -9;
    case 206: case 207: case 210: { // sendto, recvfrom, shutdown
        if (!file) return -9;
        if (file->node != SOCKET_NODE) return -88;
        if (nr != 210) return channel_io(g, file, nr);
        uint32_t how = (uint32_t)x[1];
        if (how > 2) return -22;
        Position *pos = file->position;
        Endpoint *self = &pos->channel->end[pos->side];
        if (how != 1) self->read_closed = true;
        if (how != 0) self->write_closed = true;
        return 0;
    }
    case 291: return metadata(g, resolve(g, fd, x[1], (unsigned)x[2]), x[4], true);
    default: return -38;
    }
}
