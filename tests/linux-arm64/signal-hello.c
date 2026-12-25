// SPDX-License-Identifier: GPL-3.0-or-later
// glibc AArch64 public sigaction layout (not the kernel's four-word structure).
struct info { int signo, error, code, pad, pid, uid; };
struct action {
    void (*handler)(int, const struct info *, void *);
    unsigned long mask[16];
    int flags;
    void (*restorer)(void);
};
extern int sigaction(int, const struct action *, struct action *), kill(int, int), getpid(void);
extern int puts(const char *);
static _Thread_local volatile int hit = 2;
static void handle(int sig, const struct info *info, void *context) {
    if (sig == 10 && info && info->signo == sig && info->pid == getpid() && context)
        hit += 20;
}
int main(void) {
    struct action action = {handle, {0}, 4, 0};
    if (sigaction(10, &action, 0)) return 1;
    for (int i = 0; i < 2; ++i)
        if (kill(getpid(), 10)) return 2;
    if (hit != 42) return 3;
    puts("signals: SA_SIGINFO, TLS=42");
    return 0;
}
