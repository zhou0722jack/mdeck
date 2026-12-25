// SPDX-License-Identifier: GPL-3.0-or-later
// Link only against the supplied musl; no target sysroot or CRT objects required.
extern int printf(const char *, ...);
extern int getpid(void);
extern int open(const char *, int, ...);
extern long read(int, void *, unsigned long);
extern int close(int);
extern void *malloc(unsigned long);
extern void free(void *);
extern void exit(int) __attribute__((noreturn));

static _Thread_local volatile int value = 37;

__asm__(".global _start\n"
        "_start:\n"
        "mov x0, sp\n"
        "bl hello\n");

void hello(unsigned long *stack) {
    char **argv = (char **)(stack + 1);
    if (stack[0] != 2) exit(2);
    value += 5;
    int fd = open("/etc/os-release", 0);
    char *buf = malloc(256);
    if (fd < 0 || !buf) exit(3);
    long size = read(fd, buf, 255);
    if (size < 1 || close(fd)) exit(4);
    buf[size] = 0;
    printf("musl: %s pid=%d tls=%d\n%s", argv[1], getpid(), value, buf);
    free(buf);
    exit(value);
}
