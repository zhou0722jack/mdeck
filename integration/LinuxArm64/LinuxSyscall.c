// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include <string.h>

// Linux arm64 uses negative errno values, independent of the host ABI.
enum {
    LX_EPERM = -1, LX_ESRCH = -3, LX_EBADF = -9, LX_EFAULT = -14,
    LX_EINVAL = -22, LX_EFBIG = -27, LX_ENOSYS = -38,
    GUEST_TID = 1, GUEST_USER = 1000
};

static int64_t capture(NGGuest *g, bool vector) {
    const uint32_t fd = ng_fs_output(g, (uint32_t)g->x[0]);
    if (!fd) return LX_EBADF;
    NGReport *r = g->parent ? &g->parent->report : &g->report;
    uint8_t *bytes = fd == 1 ? r->output : r->stderr_data;
    size_t *used = fd == 1 ? &r->output_size : &r->stderr_size;
    const size_t cap = fd == 1 ? sizeof r->output : sizeof r->stderr_data;
    const uint64_t count = vector ? g->x[2] : 1;
    if (count > 1024) return LX_EINVAL; // Linux IOV_MAX

    // A diagnostic write is atomic, including a writev spanning several pages.
    uint8_t pending[sizeof r->output];
    _Static_assert(sizeof r->output == sizeof r->stderr_data, "capture buffer sizes differ");
    size_t total = 0;
    for (uint64_t i = 0; i < count; ++i) {
        uint64_t iov[2] = {g->x[1], g->x[2]};
        if (vector && !ng_read(g, g->x[1] + i * sizeof iov, iov, sizeof iov, NG_R))
            return LX_EFAULT;
        if (iov[1] > cap - *used - total) return LX_EFBIG;
        if (iov[1] && !ng_read(g, iov[0], pending + total, (size_t)iov[1], NG_R))
            return LX_EFAULT;
        total += (size_t)iov[1];
    }
    memcpy(bytes + *used, pending, total);
    *used += total;
    return (int64_t)total;
}

static int64_t copy_out(NGGuest *g, uint64_t addr, const void *data, size_t size) {
    return ng_write(g, addr, data, size) ? 0 : LX_EFAULT;
}

// Deterministic diagnostic time: 1 us per interpreted instruction, starting
// at 2024-01-01 UTC for wall time. Never expose the device clock or timezone.
static int64_t guest_clock(NGGuest *g, uint32_t nr) {
    const uint64_t now = ng_time_us(g);
    uint64_t ts[2] = {now / 1000000, now % 1000000};
    const uint64_t epoch = 1704067200;
    if (nr == 169) { // gettimeofday
        ts[0] += epoch;
        const uint32_t tz[2] = {0, 0};
        if (g->x[0] && copy_out(g, g->x[0], ts, sizeof ts)) return LX_EFAULT;
        return g->x[1] ? copy_out(g, g->x[1], tz, sizeof tz) : 0;
    }
    switch ((uint32_t)g->x[0]) {
        case 0: ts[0] += epoch; break; // CLOCK_REALTIME
        case 1: case 2: case 3: case 4: case 7: break; // monotonic, CPU, raw, boot
        default: return LX_EINVAL;
    }
    if (nr == 114) { // clock_getres
        if (!g->x[1]) return 0;
        ts[0] = 0;
        ts[1] = 1;
    }
    ts[1] *= 1000;
    return copy_out(g, g->x[1], ts, sizeof ts);
}

static int64_t guest_limit(NGGuest *g, bool prlimit) {
    if (prlimit) {
        if ((uint32_t)g->x[0] && (uint32_t)g->x[0] != (g->pid ? g->pid : GUEST_TID)) return LX_ESRCH;
        if (g->x[2]) return LX_EPERM; // fixed limits
    }
    uint64_t value;
    switch ((uint32_t)g->x[prlimit ? 1 : 0]) {
        case 3: value = 1024 * 1024; break; // RLIMIT_STACK
        case 7: value = 64; break; // RLIMIT_NOFILE, GuestFS MAX_FDS
        case 9: value = NG_PAGE_SIZE * NG_PAGE_COUNT; break; // RLIMIT_AS
        default: return LX_EINVAL;
    }
    const uint64_t limits[2] = {value, value};
    if (prlimit && !g->x[3]) return 0;
    return copy_out(g, g->x[prlimit ? 3 : 1], limits, sizeof limits);
}

// Thread libraries save/restore these virtual masks around clone. Nothing here
// changes host dispositions or implements asynchronous guest signal delivery.
static int64_t signal_state(NGGuest *g, uint32_t nr) {
    uint32_t arg = (uint32_t)g->x[0];
    if (g->x[3] != sizeof(uint64_t)) return LX_EINVAL;
    if (nr == 134) {
        if (!arg || arg > 64 || (g->x[1] && (arg == 9 || arg == 19))) return LX_EINVAL;
        uint64_t action[4];
        if (g->x[1] && !ng_read(g, g->x[1], action, sizeof action, NG_R)) return LX_EFAULT;
        if (g->x[2] && !ng_write(g, g->x[2], g->sigactions[arg], sizeof action)) return LX_EFAULT;
        if (g->x[1]) {
            memcpy(g->sigactions[arg], action, sizeof action);
            if (action[0] == 1) g->pending_signals &= ~(UINT64_C(1) << (arg - 1));
        }
    } else {
        uint64_t mask = g->sigmask;
        if (g->x[1]) {
            uint64_t set;
            if (!ng_read(g, g->x[1], &set, sizeof set, NG_R)) return LX_EFAULT;
            if (arg == 0) mask |= set;
            else if (arg == 1) mask &= ~set;
            else if (arg == 2) mask = set;
            else return LX_EINVAL;
        }
        if (g->x[2] && !ng_write(g, g->x[2], &g->sigmask, sizeof mask)) return LX_EFAULT;
        g->sigmask = mask & ~((UINT64_C(1) << 8) | (UINT64_C(1) << 18));
    }
    return 0;
}

static int64_t dispatch(NGGuest *g, uint32_t nr) {
    switch (nr) {
        case 64: case 66:
            if (ng_fs_stream(g, (uint32_t)g->x[0]) || ng_fs_overlay(g, (uint32_t)g->x[0]))
                return ng_fs_call(g, nr);
            return capture(g, nr == 66);
        case 96: // set_tid_address
            g->clear_child_tid = g->x[0];
            return g->tid ? g->tid : GUEST_TID;
        case 113: case 114: case 169: return guest_clock(g, nr);
        case 129: { // kill, individual guest PIDs only
            int32_t pid = (int32_t)g->x[0];
            if (pid <= 0) return LX_ENOSYS;
            NGGuest *target = ng_process_find(g, (uint32_t)pid);
            return target ? ng_signal_send(g, target, (int32_t)g->x[1]) : LX_ESRCH;
        }
        case 130: case 131: { // tkill / tgkill: only the active guest thread
            uint32_t tid = (uint32_t)g->x[nr == 131];
            if (!tid || (nr == 131 && !g->x[0])) return LX_EINVAL;
            if (tid != (g->tid ? g->tid : GUEST_TID) ||
                (nr == 131 && (uint32_t)g->x[0] != (g->pid ? g->pid : GUEST_TID)))
                return LX_ESRCH;
            return ng_signal_send(g, g, (int32_t)g->x[nr == 131 ? 2 : 1]);
        }
        case 134: case 135: return signal_state(g, nr);
        case 136: { // rt_sigpending
            uint64_t pending = g->pending_signals & g->sigmask;
            if (g->x[1] != sizeof pending) return LX_EINVAL;
            return copy_out(g, g->x[0], &pending, sizeof pending);
        }
        case 144: case 146: // setgid, setuid: real, effective and saved IDs all match
            if ((uint32_t)g->x[0] == UINT32_MAX) return LX_EINVAL;
            return (uint32_t)g->x[0] == GUEST_USER ? 0 : LX_EPERM;
        case 155: case 156: { // getpgid, getsid: all tasks inherit the initial session and group.
            uint32_t pid = (uint32_t)g->x[0];
            if (!pid || pid == 1 || pid == g->pid || pid == g->tid) return 1;
            return LX_ESRCH;
        }
        case 158: // getgroups: no supplementary groups
            return (int32_t)g->x[0] < 0 ? LX_EINVAL : 0;
        case 160: { // uname: six Linux __NEW_UTS_LEN+1 fields
            static const char uts[6][65] = {
                "Linux", "nativeguest", "6.1.0-nativeguest", "#1 NativeGuest diagnostic",
                "aarch64", "(none)"
            };
            return copy_out(g, g->x[0], uts, sizeof uts);
        }
        case 163: case 261: return guest_limit(g, nr == 261);
        case 167: // prctl(PR_GET_NAME)
            if ((uint32_t)g->x[0] != 16) return LX_EINVAL;
            return copy_out(g, g->x[1], g->task_name, sizeof g->task_name);
        case 172: return g->pid ? g->pid : GUEST_TID;
        case 178: return g->tid ? g->tid : GUEST_TID;
        case 173: return g->ppid;
        case 174: case 175: case 176: case 177: return GUEST_USER;
        case 214: case 215: case 222: case 226: case 227: case 233:
            return ng_vm_call(g, nr);
        default:
            return ng_fs_call(g, nr);
    }
}

NGStatus ng_syscall(NGGuest *g) {
    g->retry = false;
    const uint32_t nr = (uint32_t)g->x[8];
    if (nr == 260 || (nr == 220 && !(g->x[0] & 0x10000)))
        return ng_process_call(g, nr);
    if (nr == 98 || nr == 124 || nr == 220 || (nr == 93 && g->threads))
        return ng_thread_call(g, nr);
    if (nr == 93 || nr == 94) { // exit, exit_group
        if (g->clear_child_tid) {
            const uint32_t zero = 0;
            ng_write(g, g->clear_child_tid, &zero, sizeof zero);
            g->clear_child_tid = 0;
        }
        g->report.exit_code = (int)(g->x[0] & 255);
        return NG_EXITED;
    }
    const int64_t result = dispatch(g, nr);
    if (result == -32 && !(nr == 206 && (g->x[3] & 0x4000)) &&
        !(nr == 211 && (g->x[2] & 0x4000)))
        ng_signal_send(g, g, 13); // EPIPE raises SIGPIPE unless MSG_NOSIGNAL
    if (result == NG_RETRY) {
        g->retry = true;
        return NG_RUNNING;
    }
    if (result == LX_ENOSYS) {
        g->report.last_unknown_syscall = nr;
        if (g->parent) g->parent->report.last_unknown_syscall = nr;
    }
    g->x[0] = (uint64_t)result;
    return g->term_signal ? NG_EXITED : NG_RUNNING;
}
