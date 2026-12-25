// SPDX-License-Identifier: GPL-3.0-or-later
// Included in GuestFS.c so dup/fork and close operate on one open description.
static bool ng_net_handles(uint32_t nr) {
    switch (nr) {
    case 29: case 63: case 64: case 65: case 66: case 67:
    case 200: case 201: case 202: case 203: case 204: case 205: case 206:
    case 207: case 208: case 209: case 210: case 211: case 212: case 242:
        return true;
    default: return false;
    }
}

static int64_t net_call(NGGuest *g, GuestFS *fs, File *file, uint32_t nr) {
    if (!g->allow_loopback) return -13;
    Position *parent = nr == 198 ? NULL : file->position;
    if (parent && nr != 202 && nr != 242)
        return ng_net_syscall(g, parent->net, nr, parent->nonblock);
    unsigned flags = nr == 198 ? (uint32_t)g->x[1] & ~15u :
                     nr == 242 ? (uint32_t)g->x[3] : 0;
    if (flags & ~(F_CLOEXEC | F_NONBLOCK)) return -22;
    int fd = 0;
    while (fd < MAX_FDS && fs->fd[fd].node >= 0) ++fd;
    if (fd == MAX_FDS) return -24;
    Position *pos = calloc(1, sizeof *pos);
    if (!pos) return -12;
    int rc = parent ? ng_net_accept(g, parent->net, &pos->net)
                    : ng_net_socket(g->x[1] & 15u, (unsigned)g->x[2], &pos->net);
    if (rc) {
        free(pos);
        return rc == -11 && parent && !parent->nonblock ? NG_RETRY : rc;
    }
    pos->references = 1;
    pos->nonblock = (flags & F_NONBLOCK) != 0;
    fs->fd[fd] = (File){.node = SOCKET_NODE, .flags = (flags & F_CLOEXEC) | 2, .position = pos};
    return fd;
}

// A blocked syscall may be woken by the host rather than by another guest.
// Sleep on one representative socket for at most 1 ms, then rescan the
// whole wait set in the original SVC. No watch pointer survives a slice.
static NGNetwork *net_watched(Position *pos, unsigned *events) {
    if (!pos) return NULL;
    if (pos->net) return pos->net;
    if (pos->epoll) {
        for (unsigned i = 0; i < MAX_FDS; i++) {
            NGWatch *w = &pos->epoll->slots[i];
            if (w->target && w->target->net && w->event.events) {
                *events = w->event.events;
                return w->target->net;
            }
        }
    }
    return NULL;
}

static NGNetwork *net_wait_source(NGGuest *p, unsigned *events) {
    if (!p->retry || !p->allow_loopback || !p->fs) return NULL;
    uint32_t nr = (uint32_t)p->x[8];
    GuestFS *fs = p->fs;
    if (nr == 73) {
        uint32_t count = (uint32_t)p->x[1];
        if (count > MAX_FDS) return NULL;
        GuestPollFD list[MAX_FDS];
        if (!ng_read(p, p->x[0], list, count * sizeof *list, NG_R)) return NULL;
        for (unsigned i = 0; i < count; ++i) {
            if (!ng_fs_open(p, (uint32_t)list[i].fd)) continue;
            *events = list[i].events;
            NGNetwork *net = net_watched(fs->fd[list[i].fd].position, events);
            if (net) return net;
        }
        return NULL;
    }
    if (nr != 22 && nr != 441 && !ng_net_handles(nr)) return NULL;
    uint32_t fd = (uint32_t)p->x[0];
    if (!ng_fs_open(p, fd)) return NULL;
    *events = nr == 64 || nr == 206 ? GP_OUT : GP_IN;
    return net_watched(fs->fd[fd].position, events);
}

bool ng_net_wait(NGGuest *g) {
    NGGuest *root = ng_process_at(g, 0);
    if (!root->allow_loopback) return false;
    uint64_t now = ng_time_us(root), delay = UINT64_MAX - now < 1000 ? UINT64_MAX - now : 1000;
    NGNetwork *net = NULL;
    unsigned events = 0;
    for (unsigned slot = 0; slot <= NG_MAX_CHILDREN; slot++) {
        NGGuest *p = ng_process_at(root, slot);
        if (!p || p->report.status != NG_RUNNING) continue;
        if (!net) net = net_wait_source(p, &events);
        if (p->poll_deadline && p->poll_deadline < now + delay)
            delay = p->poll_deadline > now ? p->poll_deadline - now : 0;
        if (p->futex_deadline && p->futex_deadline < now + delay)
            delay = p->futex_deadline > now ? p->futex_deadline - now : 0;
    }
    if (!net) return false;
    if (delay && ng_net_pause(net, events)) root->idle_us += delay;
    root->retry = false;
    return true;
}
