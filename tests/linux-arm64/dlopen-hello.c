// SPDX-License-Identifier: GPL-3.0-or-later
// Link only libc at startup. The guest loader has to find and relocate libm.
extern void *dlopen(const char *, int);
extern void *dlsym(void *, const char *);
extern int dlclose(void *);
extern int puts(const char *);

int main(void) {
    void *lib = dlopen("libm.so.6", 2);
    if (!lib) return 1;
    double (*sqrt_fn)(double) = (double (*)(double))dlsym(lib, "sqrt");
    if (!sqrt_fn || sqrt_fn(1764.0) != 42.0) return 2;
    if (dlclose(lib)) return 3;
    puts("dlopen: libm sqrt=42");
    return 0;
}
