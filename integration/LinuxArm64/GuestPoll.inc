// SPDX-License-Identifier: GPL-3.0-or-later
// Included after the guest descriptor and AF_UNIX helpers in GuestFS.c.
enum {
    GP_IN = 1, GP_OUT = 4, GP_ERR = 8, GP_HUP = 16, GP_NVAL = 32,
    GP_RDNORM = 64, GP_WRNORM = 256, GP_RDHUP = 8192,
    GP_ONESHOT = 1u << 30
};

typedef struct { int32_t fd; uint16_t events, revents; } GuestPollFD;
typedef struct { uint32_t events, padding; uint64_t data; } GuestEpollEvent;
_Static_assert(sizeof(GuestPollFD) == 8 && sizeof(GuestEpollEvent) == 16,
               "AArch64 Linux poll ABI");

// Watches are weak references to open file descriptions. Closing one alias
// must not cancel them, but closing the last alias must detach every watch.
typedef struct NGWatch {
    Position *target;
    struct NGWatch *next;
    int fd, node;
    GuestEpollEvent event;
} NGWatch;

typedef struct NGEpoll {
    NGWatch slots[MAX_FDS];
    unsigned cursor;
} NGEpoll;

static void poll_detach(NGWatch *w) {
    NGWatch **link = &w->target->watchers;
    while (*link != w) link = &(*link)->next;
    *link = w->next;
    *w = (NGWatch){0};
}

static void poll_release(Position *pos) {
    while (pos->watchers) poll_detach(pos->watchers);
    if (pos->epoll) {
        for (unsigned i = 0; i < MAX_FDS; ++i) {
            NGWatch *w = &pos->epoll->slots[i];
            if (w->target) poll_detach(w);
        }
        free(pos->epoll);
    }
}

static uint32_t poll_state(int node, const Position *pos) {
    uint32_t mask = 0;
    if (pos && pos->net) mask = ng_net_ready(pos->net);
    else if (pos && pos->channel) {
        const Endpoint *self = &pos->channel->end[pos->side];
        const Endpoint *peer = &pos->channel->end[pos->side ^ 1];
        if (node == PIPE_NODE) {
            if (!pos->side) {
                if (self->used) mask |= GP_IN;
                if (peer->write_closed) mask |= GP_HUP;
            } else {
                if (peer->used < sizeof peer->data) mask |= GP_OUT;
                if (peer->read_closed) mask |= GP_ERR;
            }
        } else {
            if (self->used) mask |= GP_IN;
            bool fin = self->read_closed || peer->write_closed;
            if (fin) mask |= GP_IN | GP_RDHUP;
            if (self->write_closed || peer->read_closed || peer->used < sizeof peer->data)
                mask |= GP_OUT;
            if (fin && (self->write_closed || peer->read_closed)) mask |= GP_HUP;
        }
    } else if (pos && pos->local) mask = unix_ready(pos);
    else if (node != SOCKET_NODE) mask = GP_IN | GP_OUT;
    if (mask & GP_IN) mask |= GP_RDNORM;
    if (mask & GP_OUT) mask |= GP_WRNORM;
    return mask;
}

static uint32_t poll_watch(const NGWatch *w) {
    if (!w->target || !w->event.events) return 0;
    return poll_state(w->node, w->target) & w->event.events;
}

static int poll_create(GuestFS *fs, uint32_t flags) {
    if (flags & ~F_CLOEXEC) return -22;
    for (int fd = 0; fd < MAX_FDS; ++fd) {
        if (fs->fd[fd].node >= 0) continue;
        Position *pos = calloc(1, sizeof *pos);
        if (!pos) return -12;
        pos->references = 1;
        pos->epoll = calloc(1, sizeof *pos->epoll);
        if (!pos->epoll) {
            free(pos);
            return -12;
        }
        fs->fd[fd] = (File){EPOLL_NODE, flags | 2, pos, 0};
        return fd;
    }
    return -24;
}

static int poll_ctl(NGGuest *g, NGEpoll *ep) {
    GuestFS *fs = g->fs;
    int op = (int32_t)g->x[1], fd = (int32_t)g->x[2];
    if (!ng_fs_open(g, (uint32_t)fd)) return -9;
    File *f = &fs->fd[fd];
    if (f->node == EPOLL_NODE) return f->position->epoll == ep ? -22 : -95;
    if (f->node != SOCKET_NODE && f->node != PIPE_NODE) return -1;
    if (op < 1 || op > 3) return -22;
    NGWatch *found = NULL, *empty = NULL;
    for (unsigned i = 0; i < MAX_FDS; ++i) {
        NGWatch *w = &ep->slots[i];
        if (w->target == f->position && w->fd == fd) found = w;
        if (!w->target && !empty) empty = w;
    }
    if (op != 1 && !found) return -2;
    if (op == 2) {
        poll_detach(found);
        return 0;
    }
    if (op == 1 && found) return -17;
    GuestEpollEvent event;
    if (!ng_read(g, g->x[3], &event, sizeof event, NG_R)) return -14;
    if (event.events & ~(GP_IN | GP_OUT | GP_RDNORM | GP_WRNORM | GP_ERR |
                         GP_HUP | GP_RDHUP | GP_ONESHOT)) return -95;
    if (!found) {
        if (!empty) return -28;
        found = empty;
        found->fd = fd;
        found->node = f->node;
        found->target = f->position;
        found->next = f->position->watchers;
        f->position->watchers = found;
    }
    event.events |= GP_ERR | GP_HUP;
    found->event = event;
    return 0;
}

static int poll_timeout(NGGuest *g, uint32_t nr, uint64_t *us) {
    unsigned arg = nr == 73 ? 2 : 3;
    const uint64_t *x = g->x;
    if (x[arg + 1]) {
        uint64_t mask;
        if (x[arg + 2] != sizeof mask) return -22;
        if (!ng_read(g, x[arg + 1], &mask, sizeof mask, NG_R)) return -14;
        if (mask != g->sigmask) return -38; // No temporary signal mask switching.
    }
    *us = UINT64_MAX;
    if (nr == 22) {
        int32_t ms = (int32_t)x[arg];
        if (ms >= 0) *us = (uint64_t)ms * 1000;
    } else if (x[arg]) {
        uint64_t ts[2];
        if (!ng_read(g, x[arg], ts, sizeof ts, NG_R)) return -14;
        if (ts[0] > INT64_MAX || ts[1] >= 1000000000) return -22;
        uint64_t fraction = (ts[1] + 999) / 1000;
        if (ts[0] <= (UINT64_MAX - fraction) / 1000000)
            *us = ts[0] * 1000000 + fraction;
    }
    return 0;
}

static int poll_empty(NGGuest *g, uint64_t us) {
    if (!us) return 0;
    if (us == UINT64_MAX) return NG_RETRY;
    uint64_t now = ng_time_us(g);
    if (!g->poll_deadline)
        g->poll_deadline = us > UINT64_MAX - now ? UINT64_MAX : now + us;
    return now >= g->poll_deadline ? 0 : NG_RETRY;
}

static int poll_scan(NGGuest *g, uint64_t us) {
    GuestFS *fs = g->fs;
    uint32_t count = (uint32_t)g->x[1];
    if (count > MAX_FDS) return -22;
    GuestPollFD list[MAX_FDS];
    size_t len = count * sizeof *list;
    if (count && !ng_read(g, g->x[0], list, len, NG_R)) return -14;
    int ready = 0;
    for (unsigned i = 0; i < count; ++i) {
        GuestPollFD *p = &list[i];
        p->revents = 0;
        if (p->fd < 0) continue;
        if (!ng_fs_open(g, (uint32_t)p->fd)) p->revents = GP_NVAL;
        else {
            File *f = &fs->fd[p->fd];
            if (f->node == EPOLL_NODE) {
                NGEpoll *ep = f->position->epoll;
                for (unsigned j = 0; j < MAX_FDS; ++j)
                    if (poll_watch(&ep->slots[j])) {
                        p->revents = p->events & (GP_IN | GP_RDNORM);
                        break;
                    }
            } else p->revents = poll_state(f->node, f->position) & (p->events | GP_HUP | GP_ERR);
        }
        if (p->revents) ++ready;
    }
    if (!ready && poll_empty(g, us)) return NG_RETRY;
    if (count && !ng_write(g, g->x[0], list, len)) return -14;
    return ready;
}

static int poll_wait(NGGuest *g, NGEpoll *ep, uint64_t us) {
    int limit = (int32_t)g->x[2];
    if (limit <= 0 || limit > INT32_MAX / (int)sizeof(GuestEpollEvent)) return -22;
    GuestEpollEvent events[MAX_FDS];
    unsigned selected[MAX_FDS];
    int count = 0;
    for (unsigned i = 0; i < MAX_FDS && count < limit; ++i) {
        unsigned j = (ep->cursor + i) % MAX_FDS;
        NGWatch *w = &ep->slots[j];
        uint32_t mask = poll_watch(w);
        if (!mask) continue;
        selected[count] = j;
        events[count++] = (GuestEpollEvent){mask, 0, w->event.data};
    }
    if (!count) return poll_empty(g, us);
    if (!ng_write(g, g->x[1], events, count * sizeof *events)) return -14;
    for (int i = 0; i < count; ++i) {
        NGWatch *w = &ep->slots[selected[i]];
        if (w->event.events & GP_ONESHOT) w->event.events = 0;
    }
    ep->cursor = (selected[count - 1] + 1) % MAX_FDS;
    return count;
}

static int64_t poll_dispatch(NGGuest *g, uint32_t nr) {
    GuestFS *fs = g->fs;
    if (nr == 20) return poll_create(fs, (uint32_t)g->x[0]);
    NGEpoll *ep = NULL;
    if (nr != 73) {
        uint32_t fd = (uint32_t)g->x[0];
        if (!ng_fs_open(g, fd) || fs->fd[fd].node != EPOLL_NODE) {
            // A sibling thread may have closed the epoll fd during a timed wait.
            if (nr != 21) g->poll_deadline = 0;
            return ng_fs_open(g, fd) ? -22 : -9;
        }
        ep = fs->fd[fd].position->epoll;
        if (nr == 21) return poll_ctl(g, ep);
    }
    uint64_t us;
    int rc = poll_timeout(g, nr, &us);
    if (!rc) rc = ep ? poll_wait(g, ep, us) : poll_scan(g, us);
    if (rc != NG_RETRY) g->poll_deadline = 0;
    return rc;
}
