#pragma once
#include <stdint.h>
#include <string.h>

/* Input from the Wine owner and its per-HWND Metal layer. Times in seconds.
 * A submit permits repair. Only real drawable presentation permits reveal. */
struct cs2_startup {
    uintptr_t hwnd;
    unsigned pid, tid, attempts;
    uint64_t ticket;
    double began, firstSubmit, next, expires;
    int parked, usable, seen, manual, pending, busy;
};

static inline int cs2_image(const char *image) {
    const char suffix[] = "\\game\\bin\\win64\\cs2.exe";
    size_t n = strlen(image);
    return n >= sizeof(suffix) && !strcmp(image + n - sizeof(suffix) + 1, suffix);
}

static inline int cs2_poll(struct cs2_startup *s, double now, int submitted,
                           int presented, int onScreen, int manual) {
    if (!s->hwnd || !s->pid || !s->tid || !submitted) return 0;
    if (!s->firstSubmit) s->firstSubmit = now;
    if (s->usable && onScreen && presented) {
        s->seen = 1;
        s->pending = 0;
        return 2;
    }
    if (s->busy || s->seen) return 1;
    if (s->pending && (!s->parked || now >= s->expires)) s->pending = 0;
    if (s->parked && !s->pending && now >= s->next &&
        ((manual && !s->manual) || (!s->manual && !s->attempts &&
         now - s->began < 120 && now - s->firstSubmit >= .5))) {
        s->manual = manual;
        s->attempts++;
        s->expires = now + 4;
        s->next = now + 3;
        s->pending = 1;
    }
    return 1;
}

static inline int cs2_claim(struct cs2_startup *s, double now, unsigned tid) {
    if (!s->pending || !s->parked || s->busy || s->seen ||
        s->tid != tid || now >= s->expires) return 0;
    s->pending = 0;
    s->busy = 1;
    return 1;
}
