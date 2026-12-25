// SPDX-License-Identifier: GPL-3.0-or-later
#include "NGInternal.h"
#include "RootImage.h"
#include "NGSampleData.inc"
#include <assert.h>
#include <stdio.h>
#include <string.h>

enum { CLOEXEC = 0x80000, SIGCHLD_GUEST = 17 };

// The two absolute paths are both four bytes long. The malformed ELF exercises
// rollback after path lookup and argument copying have already succeeded.
static size_t add(uint8_t *dst, const char *path, const uint8_t *data, uint64_t size) {
    const uint32_t header[] = {4, 0100755};
    memcpy(dst, header, 8);
    memcpy(dst + 8, &size, 8);
    memcpy(dst + 16, path, 4);
    memcpy(dst + 20, data, (size_t)size);
    return 20 + (size_t)size;
}

static int64_t call(NGGuest *g, uint32_t nr, uint64_t a, uint64_t b, uint64_t c) {
    g->x[0] = a;
    g->x[1] = b;
    g->x[2] = c;
    g->x[3] = 0;
    g->x[8] = nr;
    assert(ng_syscall(g) == NG_RUNNING);
    return (int64_t)g->x[0];
}

static void replace(NGGuest *g, const uint32_t fd[2], uint32_t keep) {
    const uint64_t scratch = g->sp - 128, pc = g->report.pc;
    const uint32_t pid = g->pid;
    const uint64_t argv[] = {scratch, 0};
    assert(ng_write(g, scratch, "/bad", 5));
    assert(ng_write(g, scratch + 16, argv, sizeof argv));
    g->x[0] = scratch;
    g->x[1] = scratch + 16;
    g->x[2] = 0;
    assert(ng_execve(g) == -8); // ENOEXEC
    char path[5];
    assert(ng_read(g, scratch, path, sizeof path, NG_R) && !strcmp(path, "/bad"));
    assert(g->report.pc == pc && g->pid == pid);
    assert(ng_fs_open(g, fd[0]) && ng_fs_open(g, fd[1]) && ng_fs_open(g, keep));
    assert(ng_write(g, scratch, "/new", 5));
    assert(!ng_execve(g));
    assert(g->pid == pid && g->report.pc == entries[NG_HELLO]);
    assert(!strcmp(g->task_name, "new"));
    assert(!ng_fs_open(g, fd[0]) && !ng_fs_open(g, fd[1]) && ng_fs_ipc(g, keep));
}

static void run_child(NGGuest *g, const NGGuest *child) {
    const uint64_t pc = g->report.pc;
    g->report.pc = entries[NG_LOOP];
    while (child->report.status == NG_RUNNING) assert(ng_run(g, 1) == NG_RUNNING);
    assert(child->report.status == NG_EXITED);
    g->report.pc = pc;
}

static void exercise(const NGRoot *root, bool child_exits_first) {
    const char *args[] = {"/new"};
    NGGuest *g = NULL;
    assert(ng_load_root(&g, root, 10000, 1, args) == NG_RUNNING);
    g->report.pc = entries[NG_LOOP];
    uint32_t fd[2];
    assert(!call(g, 59, g->sp - 32, CLOEXEC, 0));
    assert(ng_read(g, g->sp - 32, fd, sizeof fd, NG_R));
    int64_t dup = call(g, 23, fd[0], 0, 0);
    assert(dup >= 0);
    int64_t pid = call(g, 220, SIGCHLD_GUEST, 0, 0);
    assert(pid > 1);
    NGGuest *child = ng_process_find(g, (uint32_t)pid);
    assert(child && child->ppid == g->pid);
    replace(child, fd, (uint32_t)dup);
    assert(ng_process_find(child, g->pid) == g);
    assert(ng_fs_open(g, fd[0]) && ng_fs_open(g, fd[1]));
    assert(ng_write(g, g->sp - 64, "ipc", 3));
    assert(call(g, 64, fd[1], g->sp - 64, 3) == 3);
    assert(call(child, 63, dup, child->sp - 64, 3) == 3);
    char message[3];
    assert(ng_read(child, child->sp - 64, message, sizeof message, NG_R));
    assert(!memcmp(message, "ipc", 3));

    // The parent spins while the child exits, either before or after execve.
    if (child_exits_first) run_child(g, child);
    replace(g, fd, (uint32_t)dup);
    assert(call(g, 63, dup, g->sp - 64, 1) == 0); // Last writer closed at exec.
    assert(ng_process_find(g, (uint32_t)pid) == child);
    if (!child_exits_first) run_child(g, child);
    assert(call(g, 260, pid, g->sp - 64, 1) == pid);
    uint32_t status;
    assert(ng_read(g, g->sp - 64, &status, sizeof status, NG_R));
    assert(status == (42 << 8));
    assert(call(g, 260, pid, 0, 1) == -10); // ECHILD
    assert(ng_run(g, 32) == NG_EXITED && g->report.exit_code == 42);
    static const char output[] = "hello from linux-arm64\nhello from linux-arm64\n";
    assert(g->report.output_size == sizeof output - 1);
    assert(!memcmp(g->report.output, output, sizeof output - 1));
    ng_free(g);
}

int main(void) {
    uint8_t image[sizeof sample + 64] = "NGFS0001\002";
    size_t used = 12;
    used += add(image + used, "/bad", sample, 4);
    used += add(image + used, "/new", sample, sizeof sample);
    NGRoot *root = NULL;
    assert(!ng_root_open(&root, image, used));
    exercise(root, false);
    exercise(root, true);
    ng_root_close(root);
    puts("PASS: execve rollback, CLOEXEC, inherited pipe, live and unreaped children");
    return 0;
}
