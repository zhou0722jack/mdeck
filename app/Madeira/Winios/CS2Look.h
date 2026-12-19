#pragma once
#include <stdint.h>
#include "../../../build/cs2_motion.h"

enum look_suppression { LOOK_AUTO, LOOK_RELEASED, LOOK_ESC };

/* Shared by the Wine sampler and the UIKit poll, under lookLock.
 * A centered, tiny clip is distinct from Wine's fullscreen monitor clip.
 * A raw reader by itself also exists in menus. */
struct cs2_look {
    uint64_t ticket;
    unsigned hwnd, pid, tid;
    int cx, cy, hidden, pinned, raw, centered, suppress, manual, reader;
    double sample, hiddenSince, lastCenter, lastRaw, nextReader;
};

static inline void look_expire(struct cs2_look *s, double now) {
    if (now - s->lastCenter > .35) {
        s->lastCenter = 0;
        s->centered = 0;
    }
    if (now - s->lastRaw > .75) s->raw = 0;
}

static inline void look_observe(struct cs2_look *s, uint64_t ticket, double now,
                                unsigned hwnd, unsigned pid, unsigned tid, int target,
                                int hidden, int pinned, int cx, int cy) {
    if (!ticket || ticket != s->ticket) return;
    if (!target || !hwnd || !pid || !tid || s->hwnd != hwnd || s->pid != pid ||
        s->tid != tid || now - s->sample > .5) {
        *s = (struct cs2_look){ .ticket = ticket };
        if (!target || !hwnd || !pid || !tid) return;
    }
    s->hwnd = hwnd;
    s->pid = pid;
    s->tid = tid;
    s->sample = now;
    /* A registration or the first two warps can precede ShowCursor(FALSE).
     * Forget the previous round on exit, never on entry. */
    if ((!hidden && s->hidden) || cx != s->cx || cy != s->cy) {
        s->raw = s->centered = 0;
        s->lastCenter = 0;
    }
    if (!hidden && s->hidden) {
        if (s->suppress == LOOK_ESC) s->suppress = LOOK_AUTO;
        s->manual = 0;
    }
    if (hidden && !s->hidden) {
        s->hiddenSince = now;
        s->nextReader = 0;
    }
    look_expire(s, now);
    s->hidden = hidden;
    s->pinned = pinned;
    s->cx = cx;
    s->cy = cy;
}

static inline int look_signal(struct cs2_look *s, double now, unsigned pid, unsigned hwnd,
                               int raw, int warp, int x, int y) {
    if (!hwnd || !pid || s->pid != pid || s->hwnd != hwnd || now - s->sample > .5) return 0;
    look_expire(s, now);
    if (raw >= 0) {
        s->raw = raw;
        s->lastRaw = now;
    }
    if (warp && x >= s->cx - 2 && x <= s->cx + 2 && y >= s->cy - 2 && y <= s->cy + 2) {
        s->centered = s->lastCenter != 0;
        s->lastCenter = now;
        return 1;
    }
    return 0;
}

static inline const char *look_reason(const struct cs2_look *s, double now, int allowed,
                                      int automatic, int *capture) {
    *capture = 0;
    if (!s->hwnd || now - s->sample > .5) return "no-focus";
    if (!allowed) return "paused";
    if (s->suppress) return "released";
    if (s->manual) { *capture = 1; return "manual"; }
    if (!automatic || !s->hidden || now - s->hiddenSince < .12) return "pointer";
    if (s->pinned) { *capture = 1; return "center-clip"; }
    if (s->centered && now - s->lastCenter <= .35) { *capture = 1; return "recenter"; }
    if (s->raw && now - s->lastRaw <= .75) { *capture = 1; return s->raw == 2 ? "raw-clip" : "raw-capture"; }
    if (s->reader) { *capture = 1; return "reader-motion"; }
    return "hidden-only";
}
