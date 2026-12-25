// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"

// Linux arm64 numbers, independent of the host's signal.h.
enum {
    LX_KILL = 9, LX_CHLD = 17, LX_CONT = 18, LX_STOP = 19, LX_TTOU = 22,
    LX_URG = 23, LX_WINCH = 28, LX_RTMIN = 32, LX_IGN = 1
};

static bool ignored(const NGGuest *g, int sig) {
    if (sig == LX_KILL) return false;
    if (g->sigactions[sig][0] == LX_IGN) return true;
    return !g->sigactions[sig][0] &&
           (sig == LX_CHLD || sig == LX_CONT || sig == LX_URG || sig == LX_WINCH);
}

static void terminate(NGGuest *g, int sig) {
    g->term_signal = (uint32_t)sig;
    g->pending_signals = 0;
    g->report.status = NG_EXITED;
    g->report.exit_code = 128 + sig;
}

int64_t ng_signal_send(NGGuest *sender, NGGuest *target, int sig) {
    (void)sender; // All tasks in a session have the same virtual credentials.
    if (sig < 0 || sig > 64) return -22;
    if (!target) return -3;
    if (!sig || target->report.status != NG_RUNNING) return 0;
    // No job control, realtime queues or guest handler frames yet.
    if (sig >= LX_RTMIN || (sig >= LX_STOP && sig <= LX_TTOU)) return -38;
    if (ignored(target, sig)) return 0;
    if (sig != LX_KILL) {
        if (target->sigactions[sig][0]) return -38;
        uint64_t bit = UINT64_C(1) << (sig - 1);
        if (target->sigmask & bit) {
            target->pending_signals |= bit;
            return 0;
        }
    }
    terminate(target, sig);
    return 0;
}

void ng_signal_pending(NGGuest *g) {
    if (!g->pending_signals || g->report.status != NG_RUNNING) return;
    for (int sig = 1; sig < LX_RTMIN; ++sig) {
        uint64_t bit = UINT64_C(1) << (sig - 1);
        if (!(g->pending_signals & bit)) continue;
        if (ignored(g, sig)) {
            g->pending_signals &= ~bit;
        } else if (!(g->sigmask & bit) && !g->sigactions[sig][0]) {
            terminate(g, sig);
            return;
        }
    }
}
