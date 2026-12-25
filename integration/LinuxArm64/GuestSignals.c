// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <string.h>

// Linux arm64 numbers, independent of the host's signal.h.
enum {
    LX_KILL = 9, LX_CHLD = 17, LX_CONT = 18, LX_STOP = 19, LX_TTOU = 22,
    LX_URG = 23, LX_WINCH = 28, LX_RTMIN = 32, LX_IGN = 1, LX_SEGV = 11,
    LX_SIGINFO = 4, LX_RESTORER = 0x04000000, LX_RESTART = 0x10000000,
    LX_NODEFER = 0x40000000, FPSIMD_MAGIC = 0x46508001
};

// AArch64 rt_sigframe, including 16-byte alignment of mcontext.__reserved.
// Use fixed-width fields; the host signal ABI is unrelated.
typedef struct {
    uint32_t signo, error, code, pad, pid, uid;
    uint8_t other[104];
} SignalInfo;

typedef struct {
    uint32_t magic, size, fpsr, fpcr;
    uint8_t v[32][16];
} FPRecord;

typedef struct {
    SignalInfo info;
    uint64_t flags, link, alt_sp, alt_flags, alt_size, mask[16], align;
    uint64_t fault_address, x[31], sp, pc, pstate, pad;
    FPRecord fp;
    uint8_t remaining[4096 - sizeof(FPRecord)];
    uint64_t saved_fp, saved_lr;
} SignalFrame;

_Static_assert(offsetof(SignalFrame, flags) == 128, "siginfo_t size");
_Static_assert(offsetof(SignalFrame, fault_address) == 128 + 176, "uc_mcontext");
_Static_assert(offsetof(SignalFrame, fp) == 128 + 176 + 288, "fpsimd context");
_Static_assert(offsetof(SignalFrame, saved_fp) == 4688, "rt_sigframe size");

static uint64_t maskable(uint64_t mask) {
    return mask & ~((UINT64_C(1) << (LX_KILL - 1)) | (UINT64_C(1) << (LX_STOP - 1)));
}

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

// A guest-only RX page provides a return sequence for libc without SA_RESTORER.
static uint64_t restorer(NGGuest *g, const uint64_t *action) {
    if (action[1] & LX_RESTORER) return action[2];
    if (g->signal_restorer) return g->signal_restorer;
    const uint32_t code[] = {0xd2801168u, 0xd4000001u}; // mov x8,#139; svc #0
    for (uint64_t addr = 0x10000; addr < 0x20000; addr += NG_PAGE_SIZE) {
        if (ng_map_segment(g, addr, (const uint8_t *)code, sizeof code, sizeof code,
                           NG_R | NG_X) == NG_RUNNING) {
            g->signal_restorer = addr;
            return addr;
        }
    }
    return 0;
}

static bool enter_handler(NGGuest *g, int sig, uint64_t bit) {
    uint64_t *action = g->sigactions[sig];
    const uint64_t flags = action[1];
    if (g->sp < sizeof(SignalFrame) || (action[0] & 3) ||
        !ng_accessible(g, action[0], 4, NG_X)) return false;
    uint64_t base = (g->sp - sizeof(SignalFrame)) & ~UINT64_C(15);
    uint64_t lr = restorer(g, action);
    if (!lr || (lr & 3) || !ng_accessible(g, lr, 4, NG_X)) return false;

    SignalFrame f = {0};
    f.info.signo = (uint32_t)sig;
    f.info.pid = g->signal_sender[sig];
    f.info.uid = 1000;
    f.alt_flags = 2; // SS_DISABLE
    f.mask[0] = g->sigmask;
    memcpy(f.x, g->x, sizeof f.x);
    f.sp = g->sp;
    f.pc = g->report.pc;
    // ppoll and epoll_pwait are interrupted even with SA_RESTART.
    if (g->retry && (!(flags & LX_RESTART) || g->x[8] == 73 || g->x[8] == 22 ||
                     g->x[8] == 441)) {
        f.pc += 4;
        f.x[0] = (uint64_t)-4; // EINTR
        g->poll_deadline = 0;
    }
    f.pstate = g->nzcv;
    f.fp.magic = FPSIMD_MAGIC;
    f.fp.size = sizeof f.fp;
    f.fp.fpcr = g->fpcr;
    f.fp.fpsr = g->fpsr;
    memcpy(f.fp.v, g->v, sizeof f.fp.v);
    f.saved_fp = g->x[29];
    f.saved_lr = g->x[30];
    if (!ng_write(g, base, &f, sizeof f)) return false;

    g->retry = false;
    g->exclusive_size = 0;
    g->sigmask = maskable(g->sigmask | action[3] | ((flags & LX_NODEFER) ? 0 : bit));
    g->x[0] = (uint64_t)sig;
    if (flags & LX_SIGINFO) {
        g->x[1] = base;
        g->x[2] = base + offsetof(SignalFrame, flags);
    }
    g->x[29] = base + offsetof(SignalFrame, saved_fp);
    g->x[30] = lr;
    g->sp = base;
    g->report.pc = action[0];
    if (flags & UINT64_C(0x80000000)) action[0] = 0; // SA_RESETHAND
    return true;
}

NGStatus ng_signal_return(NGGuest *g) {
    SignalFrame f;
    if ((g->sp & 15) || !ng_read(g, g->sp, &f, offsetof(SignalFrame, saved_fp), NG_R) ||
        f.fp.magic != FPSIMD_MAGIC || f.fp.size != sizeof f.fp ||
        (f.pstate & ~UINT64_C(0xf0000000)) || (f.pc & 3) ||
        !ng_accessible(g, f.pc, 4, NG_X)) {
        terminate(g, LX_SEGV);
        return NG_EXITED;
    }
    memcpy(g->x, f.x, sizeof g->x);
    memcpy(g->v, f.fp.v, sizeof g->v);
    g->fpcr = f.fp.fpcr;
    g->fpsr = f.fp.fpsr;
    g->nzcv = (uint32_t)f.pstate;
    g->sp = f.sp;
    g->report.pc = f.pc;
    g->sigmask = maskable(f.mask[0]);
    g->exclusive_size = 0;
    return NG_RUNNING;
}

int64_t ng_signal_send(NGGuest *sender, NGGuest *target, int sig) {
    if (sig < 0 || sig > 64) return -22;
    if (!target) return -3;
    if (!sig || target->report.status != NG_RUNNING) return 0;
    // Standard signals coalesce. No job control or queued realtime signals.
    if (sig >= LX_RTMIN || (sig >= LX_STOP && sig <= LX_TTOU)) return -38;
    if (ignored(target, sig)) return 0;
    if (sig != LX_KILL) {
        uint64_t bit = UINT64_C(1) << (sig - 1);
        if ((target->sigmask & bit) || target->sigactions[sig][0]) {
            if (!(target->pending_signals & bit))
                target->signal_sender[sig] = sender ? sender->pid : 0;
            target->pending_signals |= bit;
            if (!(target->sigmask & bit)) ng_futex_interrupt(target);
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
        } else if (!(g->sigmask & bit)) {
            g->pending_signals &= ~bit;
            if (!g->sigactions[sig][0]) terminate(g, sig);
            else if (!enter_handler(g, sig, bit)) terminate(g, LX_SEGV);
            return;
        }
    }
}
