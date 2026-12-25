// SPDX-License-Identifier: GPL-3.0-or-later
// Guest-local AF_UNIX streams. Position owns the socket across dup, fork and exec.
// Pathnames are scoped to live open descriptions in this process family.
enum { UNIX_PATH_MAX = 108, UNIX_MAX_PENDING = 16 };

typedef struct {
    uint16_t family;
    uint8_t path[UNIX_PATH_MAX];
} UnixAddress;

typedef struct NGUnixState {
    UnixAddress local, peer;
    unsigned local_len, peer_len;
    bool bound, unlinked;
    unsigned backlog, count;
    File pending[UNIX_MAX_PENDING];
} NGUnixState;

static void unix_destroy(Position *pos) {
    NGUnixState *state = pos->local;
    if (!state) return;
    for (unsigned i = 0; i < state->count; ++i) close_file(&state->pending[i]);
    free(state);
    pos->local = NULL;
}

static inline uint32_t unix_ready(const Position *pos) {
    // POLLIN for a listener with pending connections, POLLHUP before connect.
    return pos->local->backlog ? (pos->local->count != 0) : 16u;
}

static int unix_address(NGGuest *g, UnixAddress *addr) {
    uint32_t len = (uint32_t)g->x[2];
    if (len <= 2 || len > sizeof *addr) return -22;
    if (!ng_read(g, g->x[1], addr, len, NG_R)) return -14;
    if (addr->family != 1) return -22;
    if (!addr->path[0]) return (int)len; // Abstract names include embedded NULs.
    size_t i = 0;
    while (i < len - 2 && addr->path[i]) ++i;
    return (int)(2 + i + (i < UNIX_PATH_MAX));
}

static int unix_copy_address(NGGuest *g, const UnixAddress *addr, uint32_t len) {
    uint32_t cap;
    if (!ng_read(g, g->x[2], &cap, sizeof cap, NG_R) ||
        !ng_accessible(g, g->x[2], sizeof cap, NG_W)) return -14;
    if ((int32_t)cap < 0) return -22;
    if (cap && !ng_write(g, g->x[1], addr, cap < len ? cap : len)) return -14;
    return ng_write(g, g->x[2], &len, sizeof len) ? 0 : -14;
}

static NGUnixState *unix_lookup(NGGuest *g, const UnixAddress *addr, unsigned len) {
    for (unsigned i = 0; i <= NG_MAX_CHILDREN; ++i) {
        NGGuest *owner = ng_process_at(g, i);
        GuestFS *fs = owner ? owner->fs : NULL;
        if (!fs) continue;
        for (int fd = 0; fd < MAX_FDS; ++fd) {
            Position *pos = fs->fd[fd].position;
            NGUnixState *s = pos ? pos->local : NULL;
            if (s && s->bound && !s->unlinked && s->local_len == len && !memcmp(&s->local, addr, len))
                return s;
        }
    }
    return NULL;
}

static int unix_unlink(NGGuest *g, int dirfd, uint64_t path, unsigned flags) {
    if (flags) return -2;
    char text[MAX_PATH_BYTES];
    int err = copy_path(g, path, text);
    if (err) return err;
    size_t n = strlen(text);
    if (!n || n > UNIX_PATH_MAX || (*text != '/' && dirfd != AT_CWD)) return -2;
    UnixAddress addr = {.family = 1};
    memcpy(addr.path, text, n);
    NGUnixState *s = unix_lookup(g, &addr, (unsigned)(2 + n + (n < UNIX_PATH_MAX)));
    if (!s) return -2;
    s->unlinked = true;
    return 0;
}

static int unix_vacant(GuestFS *fs) {
    for (int i = 0; i < MAX_FDS; ++i)
        if (fs->fd[i].node < 0) return i;
    return -24;
}

static Position *unix_position(void) {
    Position *pos = calloc(1, sizeof *pos);
    if (!pos) return NULL;
    pos->local = calloc(1, sizeof *pos->local);
    if (!pos->local) {
        free(pos);
        return NULL;
    }
    pos->references = 1;
    pos->local->local.family = 1;
    pos->local->local_len = 2;
    return pos;
}

static int unix_connect(NGGuest *g, Position *pos, const UnixAddress *addr, unsigned len) {
    NGUnixState *client = pos->local;
    if (pos->channel) return -106; // EISCONN
    if (client->backlog) return -22;
    NGUnixState *listener = unix_lookup(g, addr, len);
    if (!listener) return addr->path[0] ? -2 : -111;
    if (!listener->backlog) return -111;
    if (listener->count >= listener->backlog) return pos->nonblock ? -11 : NG_RETRY;

    Channel *channel = calloc(1, sizeof *channel);
    if (!channel) return -12;
    Position *server = unix_position();
    if (!server) {
        free(channel);
        return -12;
    }
    pos->channel = server->channel = channel;
    server->side = 1;
    client->peer = server->local->local = listener->local;
    client->peer_len = server->local->local_len = listener->local_len;
    server->local->peer = client->local;
    server->local->peer_len = client->local_len;
    listener->pending[listener->count++] = (File){SOCKET_NODE, 2, server, 0};
    return 0;
}

static int unix_accept(NGGuest *g, Position *pos, uint32_t flags) {
    GuestFS *fs = g->fs;
    NGUnixState *s = pos->local;
    if (flags & ~(F_CLOEXEC | F_NONBLOCK)) return -22;
    if (!s->backlog) return -22;
    int fd = unix_vacant(fs);
    if (fd < 0) return fd;
    if (!s->count) return pos->nonblock ? -11 : NG_RETRY;
    Position *accepted = s->pending[0].position;
    if (g->x[1]) {
        int err = unix_copy_address(g, &accepted->local->peer, accepted->local->peer_len);
        if (err) return err;
    }
    accepted->nonblock = (flags & F_NONBLOCK) != 0;
    fs->fd[fd] = s->pending[0];
    fs->fd[fd].flags |= flags & F_CLOEXEC;
    --s->count;
    memmove(s->pending, s->pending + 1, s->count * sizeof *s->pending);
    return fd;
}

static int64_t ng_unix_call(NGGuest *g, uint32_t nr) {
    GuestFS *fs = g->fs;
    unsigned flags = (uint32_t)g->x[1];
    if (nr == 198) {
        if ((uint32_t)g->x[0] != 1) return -97;
        if ((flags & 15) != 1) return -94;
        if (flags & ~(15 | F_NONBLOCK | F_CLOEXEC)) return -22;
        if ((uint32_t)g->x[2]) return -93;
        int fd = unix_vacant(fs);
        if (fd < 0) return fd;
        Position *pos = unix_position();
        if (!pos) return -12;
        pos->nonblock = (flags & F_NONBLOCK) != 0;
        fs->fd[fd] = (File){SOCKET_NODE, 2 | (flags & F_CLOEXEC), pos, 0};
        return fd;
    }
    uint32_t fd = (uint32_t)g->x[0];
    if (fd >= MAX_FDS || fs->fd[fd].node < 0) return -9;
    Position *pos = fs->fd[fd].position;
    if (!pos || !pos->local) return -88;
    NGUnixState *s = pos->local;
    switch (nr) {
        case 200: case 203: { // bind, connect
            UnixAddress addr = {0};
            int len = unix_address(g, &addr);
            if (len < 0) return len;
            if (nr == 203) return unix_connect(g, pos, &addr, (unsigned)len);
            if (s->bound || pos->channel) return -22;
            if (unix_lookup(g, &addr, (unsigned)len)) return -98;
            s->local = addr;
            s->local_len = (unsigned)len;
            s->bound = true;
            return 0;
        }
        case 201: // listen
            if (!s->bound || pos->channel) return -22;
            s->backlog = flags >= UNIX_MAX_PENDING ? UNIX_MAX_PENDING : flags + 1;
            return 0;
        case 202: case 242: return unix_accept(g, pos, nr == 242 ? (uint32_t)g->x[3] : 0);
        case 204: return unix_copy_address(g, &s->local, s->local_len);
        case 205: return pos->channel ? unix_copy_address(g, &s->peer, s->peer_len) : -107;
        default: return -38;
    }
}
