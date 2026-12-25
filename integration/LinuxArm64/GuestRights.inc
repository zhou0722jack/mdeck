// SPDX-License-Identifier: GPL-3.0-or-later
// Linux AArch64 msghdr and cmsghdr, independent of host socket types.
typedef struct {
    uint64_t name;
    uint32_t namelen, reserved;
    uint64_t iov, count, control, capacity;
    uint32_t flags, padding;
} NGMessage;

typedef struct {
    uint64_t length;
    int32_t level, type;
} NGControl;

_Static_assert(sizeof(NGMessage) == 56 && sizeof(NGControl) == 16, "guest message layout");

// Offsets are relative to the unread stream. Retain descriptions rather than
// fd numbers, since the sender may immediately close and reuse its slots.
typedef struct NGDelivery {
    struct NGDelivery *next;
    size_t start, end, count;
    File files[];
} NGDelivery;

static void rights_consume(Endpoint *queue, size_t bytes) {
    while (queue->rights && queue->rights->start < bytes) {
        NGDelivery *d = queue->rights;
        queue->rights = d->next;
        for (size_t i = 0; i < d->count; ++i) close_file(&d->files[i]);
        free(d);
    }
    for (NGDelivery *d = queue->rights; d; d = d->next) {
        d->start -= bytes;
        d->end -= bytes;
    }
}

static int64_t rights_send(NGGuest *g, File *file, NGMessage *msg, GuestIOVec *iov, unsigned flags) {
    Position *pos = file->position;
    Endpoint *peer = &pos->channel->end[pos->side ^ 1];
    GuestFS *fs = g->fs;
    int32_t fds[MAX_FDS];
    size_t count = 0, len = (size_t)msg->capacity;
    if (len && len < sizeof(NGControl)) return -22;
    if (len > MAX_FDS * 24) return -90;
    if (len && !ng_accessible(g, msg->control, len, NG_R)) return -14;
    for (size_t off = 0; off + sizeof(NGControl) <= len; ) {
        NGControl hdr;
        if (!ng_read(g, msg->control + off, &hdr, sizeof hdr, NG_R)) return -14;
        if (hdr.length < sizeof hdr || hdr.length > len - off) return -22;
        if (hdr.level != 1 || hdr.type != 1) return -95; // SOL_SOCKET, SCM_RIGHTS
        size_t size = (size_t)hdr.length - sizeof hdr;
        if (size % 4 || size / 4 > MAX_FDS - count) return -22;
        if (!ng_read(g, msg->control + off + sizeof hdr, fds + count, size, NG_R)) return -14;
        count += size / 4;
        off += ((size_t)hdr.length + 7) & ~(size_t)7;
    }
    if (!count) return transfer(g, file, true, flags, iov, (size_t)msg->count);
    for (size_t i = 0; i < count; ++i) {
        if (!ng_fs_open(g, (uint32_t)fds[i])) return -9;
        // Do not create socket reference cycles requiring a Unix GC.
        if (fs->fd[fds[i]].node == SOCKET_NODE) return -95;
    }
    size_t outstanding = count;
    NGDelivery **tail = &peer->rights;
    while (*tail) {
        outstanding += (*tail)->count;
        tail = &(*tail)->next;
    }
    if (outstanding > MAX_FDS) return -109; // ETOOMANYREFS
    NGDelivery *d = calloc(1, sizeof *d + count * sizeof(File));
    if (!d) return -12;
    d->start = peer->used;
    int64_t sent = transfer(g, file, true, flags, iov, (size_t)msg->count);
    if (sent <= 0) {
        free(d);
        return sent;
    }
    d->end = peer->used;
    d->count = count;
    for (size_t i = 0; i < count; ++i) {
        d->files[i] = fs->fd[fds[i]];
        if (d->files[i].position) ++d->files[i].position->references;
    }
    *tail = d;
    return sent;
}

static int64_t rights_receive(NGGuest *g, File *file, NGMessage *msg, GuestIOVec *iov, unsigned flags) {
    GuestFS *fs = g->fs;
    Position *pos = file->position;
    Endpoint *queue = &pos->channel->end[pos->side];
    NGDelivery *d = queue->rights;
    if (!ng_accessible(g, g->x[1], sizeof *msg, NG_W)) return -14;
    size_t room = d ? d->end : queue->used;
    size_t n = 0;
    for (size_t i = 0; i < msg->count; ++i) {
        if (!queue->used) break; // Let transfer handle EOF and blocking.
        if (iov[i].length > room - n) iov[i].length = room - n;
        n += (size_t)iov[i].length;
    }

    int32_t slots[MAX_FDS];
    size_t accepted = 0, control = 0;
    msg->flags = flags & 0x40000000u; // MSG_CMSG_CLOEXEC
    msg->namelen = 0;
    if (d && n > d->start) {
        size_t fits = msg->capacity > 16 ? (size_t)((msg->capacity - 16) / 4) : 0;
        for (int i = 0; i < MAX_FDS && accepted < fits && accepted < d->count; ++i)
            if (fs->fd[i].node < 0) slots[accepted++] = i;
        if (accepted < d->count) msg->flags |= 8; // MSG_CTRUNC
        if (accepted) {
            control = (16 + accepted * 4 + 7) & ~(size_t)7;
            if (control > msg->capacity) control = (size_t)msg->capacity;
            if (!ng_accessible(g, msg->control, control, NG_W)) return -14;
        }
    }
    msg->capacity = control;
    // Keep the queue intact until all destinations have been validated.
    int64_t got = transfer(g, file, false, flags | 2u, iov, (size_t)msg->count);
    if (got < 0) return got;
    if (accepted) {
        NGControl hdr = {16 + accepted * 4, 1, 1};
        uint8_t bytes[16 + MAX_FDS * 4] = {0};
        memcpy(bytes, &hdr, sizeof hdr);
        memcpy(bytes + sizeof hdr, slots, accepted * 4);
        if (!ng_write(g, msg->control, bytes, control)) return -14;
    }
    if (!ng_write(g, g->x[1], msg, sizeof *msg)) return -14;
    for (size_t i = 0; i < accepted; ++i) {
        File *alias = &fs->fd[slots[i]];
        *alias = d->files[i];
        alias->flags = (alias->flags & ~F_CLOEXEC) | (flags & 0x40000000u ? F_CLOEXEC : 0);
        if (alias->position) ++alias->position->references;
    }
    if (!(flags & 2u)) {
        rights_consume(queue, (size_t)got);
        queue->used -= (size_t)got;
        memmove(queue->data, queue->data + got, queue->used);
    }
    return got;
}

static int64_t rights_message(NGGuest *g, File *file, bool sending) {
    if (!file) return -9;
    if (file->node != SOCKET_NODE) return -88;
    if (!file->position || !file->position->channel) return -107;
    unsigned flags = (unsigned)g->x[2];
    if (flags & ~(0x40u | (sending ? 0x4000u : 0x40000002u))) return -95;
    NGMessage msg;
    if (!ng_read(g, g->x[1], &msg, sizeof msg, NG_R)) return -14;
    if (sending && msg.name && msg.namelen) return -106;
    if (msg.count > 1024) return -90;
    size_t size = (size_t)msg.count * sizeof(GuestIOVec);
    GuestIOVec *iov = size ? malloc(size) : NULL;
    if (size && !iov) return -12;
    int64_t result = -14;
    if (!size || ng_read(g, msg.iov, iov, size, NG_R)) {
        result = sending ? rights_send(g, file, &msg, iov, flags)
                         : rights_receive(g, file, &msg, iov, flags);
    }
    free(iov);
    return result;
}
