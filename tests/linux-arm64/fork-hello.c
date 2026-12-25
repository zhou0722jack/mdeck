// SPDX-License-Identifier: GPL-3.0-or-later
// Link with the Debian AArch64 glibc CRT. No host headers required.
extern int fork(void), getpid(void), getppid(void), waitpid(int, int *, int);
extern int printf(const char *, ...);
extern long write(int, const void *, unsigned long);
extern void _exit(int) __attribute__((noreturn));

static volatile int token = 17;
static _Thread_local volatile int local = 31;

int main(void) {
    int pid = fork();
    if (pid < 0) return 2;
    if (!pid) {
        token = 9;
        local += 11;
        if (getpid() != 2 || getppid() != 1) _exit(1);
        if (write(1, "child\n", 6) != 6) _exit(2);
        _exit(local);
    }
    int status = 0;
    int reaped = waitpid(pid, &status, 0);
    printf("parent: pid=%d child=%d status=%d token=%d\n", getpid(), reaped, status, token);
    return !(pid == 2 && reaped == pid && status == (42 << 8) && token == 17 && local == 31);
}
