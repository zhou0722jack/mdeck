#!/usr/bin/env python3
"""Case-insensitive lookups are answered from cached directory listings
(MADEIRA_DIRCACHE, on by default); no Wine.

find_file_in_dir answers a name it cannot stat in its exact case by asking for
the volume's case sensitivity and reading the whole directory, and
lookup_unix_name does both again for the reparse name ("name?"). Team Fortress
2 spent ~90% of its loading thread there on an iPhone, also during play. The
listings are now kept per directory (dircache_find) and trusted for a short
window while nothing changed through Wine. A notification or expiry refreshes
the listing even when timestamps do not change. A zero window validates hits
against disk and re-reads misses.

The runtime part cuts the cache out of dlls/ntdll/unix/file.c and compiles it on
the host with stand-ins (and AddressSanitizer), then checks it against a
brute-force case-insensitive search of real directories: exact and other-case
names, absent names, names created and deleted by another writer (seen at once
after dircache_changed, within the trust window otherwise, at once with a
window of 0), a renamed directory, a directory that cannot be listed or is not a
directory (left to the scan), a flush past the cache's size limit, and four
threads looking up while a fifth creates and deletes files.

In the source: find_file_in_dir asks the cache only for root lookups that may
ignore case and are not short names, before its own shortcut; the cache locks
with pthread_mutex_lock (process_exiting is shared by every pseudo-process);
open_unix_file and every delete, mkdir, rename and link in the iOS wineserver
report changes; the catalog lists both switches.
"""
from pathlib import Path
import os, re, shutil, subprocess, sys, tempfile

root = Path(__file__).resolve().parents[2]
# Exercise the actual iOS patch without applying it to the user's submodule.
relative = Path("dlls/ntdll/unix/file.c")
patch = root / "build/ntdll-unix/patches/0004-dircache-refresh.patch"
with tempfile.TemporaryDirectory() as folder:
    target = Path(folder) / relative
    target.parent.mkdir(parents=True)
    shutil.copyfile(root / "wine" / relative, target)
    apply = ["git", "apply"]
    if subprocess.run(apply + ["--reverse", "--check", str(patch)], cwd=folder,
                      capture_output=True).returncode == 0:
        subprocess.run(apply + ["--reverse", str(patch)], cwd=folder, check=True)
    original = target.read_text()
    subprocess.run(apply + ["--whitespace=error", str(patch)], cwd=folder, check=True)
    src = target.read_text()
assert 'bash "$BUILD_DIR/apply-patches.sh"' in (root / "build/ntdll-unix/build.sh").read_text()
assert 'compile_one "$src" "$name"' in (root / "build/ntdll-unix/build.sh").read_text()
fd = (root / "build/wineserver/fd_ios.c").read_text()
ok = True


def check(what, cond):
    global ok
    print(("ok   " if cond else "FAIL ") + what)
    ok &= bool(cond)


start = src.index("/* Madeira: directory listings kept in memory for case-insensitive lookups.")
end = src.index("#endif /* WINE_IOS */", start)
cut = src[start:end]
old_start = original.index("/* Madeira: directory listings kept in memory for case-insensitive lookups.")
old_cut = original[old_start:original.index("#endif /* WINE_IOS */", old_start)]
check("cache found in file.c", "static int dircache_find(" in cut and "void madeira_dircache_changed(void)" in cut)
check("locked with pthread_mutex_lock only",
      cut.count("pthread_mutex_lock( &dircache_mutex )") == 3 and not re.search(r"(?<!pthread_)mutex_lock\(", cut))

ffd = src[src.index("static NTSTATUS find_file_in_dir("):]
ffd = ffd[:ffd.index("\n}\n")]
hook = ffd.index("dircache_find( unix_name, pos, name, length, unix_name + pos + 1 )")
check("find_file_in_dir asks the cache before its shortcut, for root lookups that ignore case",
      hook < ffd.index("/* try a shortcut for this directory */")
      and "!check_case && root_fd == AT_FDCWD && pos > 1 && unix_name[0] == '/'" in ffd[:hook])
check("short names (PROGRA~1) skip the cache",
      "!(length >= 8 && name[4] == '~' && is_legal_8dot3_name( name, length ))" in ffd[:hook])

ouf = src[src.index("NTSTATUS open_unix_file("):]
ouf = ouf[:ouf.index("\n}\n")]
check("open_unix_file reports a create", "disposition != FILE_OPEN && disposition != FILE_OVERWRITE) dircache_changed();" in ouf)

check("server declares the hook weak", "extern void madeira_dircache_changed(void) __attribute__((weak));" in fd)
def follows(call, within=200):
    """every occurrence of call is followed by dircache_changed() soon after"""
    spots = [m.start() for m in re.finditer(re.escape(call), fd)]
    return bool(spots) and all("dircache_changed();" in fd[s:s + within] for s in spots)
check("server reports delete on close", follows("else unlink( fd->unix_name );", 60))
check("server reports the read-only link replacement", follows("if (unlink( name ) == -1) goto keep;", 60))
check("server reports mkdir", follows("if (mkdir( name, *mode ) != -1)\n            {\n                dircache_changed();", 120))
check("server reports renames and links",
      follows("if (rename( fd->unix_name, reparse_name ))", 200)
      and follows("if (rename( fd->unix_name, base_name ) < 0)", 160)
      and follows("if (link( fd->unix_name, name ))", 160)
      and re.search(r'if \(rename\( fd->unix_name, name \)\)\s*\{[^{}]*goto failed;\s*\}\s*'
                    r'(?:if \(acf_log_wanted[^\n]*\n\s*)*dircache_changed\(\);', fd) is not None)

cat = (root / "app/Madeira/ConfigCatalog.generated.swift").read_text()
check("catalog lists MADEIRA_DIRCACHE and MADEIRA_DIRCACHE_TTL_MS",
      'key: "env.MADEIRA_DIRCACHE"' in cat and 'key: "env.MADEIRA_DIRCACHE_TTL_MS"' in cat)

harness = r'''
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include <errno.h>
#include <fcntl.h>
#include <time.h>
#include <unistd.h>
#include <pthread.h>
#include <dirent.h>
#include <limits.h>
#include <sys/stat.h>
#include <assert.h>
#ifdef __APPLE__
#include <sys/attr.h>
#endif
#ifdef __linux__
#define st_mtimespec st_mtim
#define st_ctimespec st_ctim
#endif
typedef uint16_t WCHAR; typedef int BOOL; typedef uint64_t ULONGLONG;
#define TRUE 1
#define FALSE 0
#define MAX_DIR_ENTRY_LEN 255
#define ERR(...) fprintf(stderr, __VA_ARGS__)
static WCHAR ntdll_towupper(WCHAR c) { return (c >= 'a' && c <= 'z') ? c - 32 : (c >= 0xe0 && c <= 0xfe && c != 0xf7) ? c - 32 : c; }
static int wcsnicmp(const WCHAR *a, const WCHAR *b, int n)
{
    int r = 0;
    for (; n > 0; n--, a++, b++) if ((r = ntdll_towupper(*a) - ntdll_towupper(*b)) || !*a) break;
    return r;
}
/* UTF-8 (up to 3 bytes) to UTF-16, enough for the names below */
static int ntdll_umbstowcs(const char *s, int len, WCHAR *out, int max)
{
    int n = 0, i = 0;
    while (i < len && n < max)
    {
        unsigned char c = s[i];
        if (c < 0x80) { out[n++] = c; i++; }
        else if ((c & 0xe0) == 0xc0) { out[n++] = ((c & 0x1f) << 6) | (s[i+1] & 0x3f); i += 2; }
        else { out[n++] = ((c & 0x0f) << 12) | ((s[i+1] & 0x3f) << 6) | (s[i+2] & 0x3f); i += 3; }
    }
    return n;
}
/* Stop one reader at EOF so a later snapshot can publish first. Also
 * inject an I/O error after a partial read, independently of permissions. */
static pthread_mutex_t gate = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t signal_gate = PTHREAD_COND_INITIALIZER;
static int paused, resume;
static _Thread_local int pause_eof, fail_after, repeat_entry;
static struct dirent *test_readdir(DIR *dir)
{
    struct dirent *de;
    if (fail_after && !--fail_after) { errno = EIO; return NULL; }
    if (repeat_entry) {
        static struct dirent repeated;
        strcpy(repeated.d_name, "duplicate");
        if (!--repeat_entry) abort(); /* one past the allowed lookahead */
        return &repeated;
    }
    de = readdir(dir);
    if (!de && pause_eof) {
        int saved = errno;
        pthread_mutex_lock(&gate);
        paused = 1;
        pthread_cond_signal(&signal_gate);
        while (!resume) pthread_cond_wait(&signal_gate, &gate);
        pthread_mutex_unlock(&gate);
        errno = saved;
    }
    return de;
}
#define readdir test_readdir
#include "cut.c"
#undef readdir

static int fails;
#define CHECK(what, cond) do { if (!(cond)) { printf("FAIL %s (line %d)\n", what, __LINE__); fails++; } } while (0)

static int w(const char *s, WCHAR *out) { return ntdll_umbstowcs(s, strlen(s), out, MAX_DIR_ENTRY_LEN); }

/* what find_file_in_dir's scan would answer */
static int brute(const char *dir, const char *name, char *out)
{
    WCHAR want[256], have[256];
    int wl = w(name, want), r = 0;
    DIR *d = opendir(dir);
    struct dirent *de;
    if (!d) return -1;
    while ((de = readdir(d)))
    {
        int hl = w(de->d_name, have);
        if (hl == wl && !wcsnicmp(have, want, wl)) { strcpy(out, de->d_name); r = 1; break; }
    }
    closedir(d);
    return r;
}

static int find(const char *dir, const char *name, char *out)
{
    WCHAR wn[256];
    int wl = w(name, wn);
    return dircache_find(dir, strlen(dir), wn, wl, out);
}

static void touch(const char *dir, const char *name)
{
    char p[PATH_MAX];
    snprintf(p, sizeof(p), "%s/%s", dir, name);
    int fd = open(p, O_CREAT | O_WRONLY, 0644);
    assert(fd >= 0 && !close(fd));
}

static void rmf(const char *dir, const char *name)
{
    char p[PATH_MAX];
    snprintf(p, sizeof(p), "%s/%s", dir, name);
    unlink(p);
}

static void restore_time(const char *path, const struct stat *before)
{
    struct timespec times[2] = { {0, UTIME_OMIT}, before->st_mtimespec };
    struct stat after;
    assert(!utimensat(AT_FDCWD, path, times, 0) && !stat(path, &after));
    assert(before->st_dev == after.st_dev && before->st_ino == after.st_ino);
    assert(before->st_mtimespec.tv_sec == after.st_mtimespec.tv_sec &&
           before->st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec);
}

/* The same sequence must reproduce the stale negative in unpatched Wine. */
static void held_time(const char *dir, int original)
{
    struct stat before;
    struct timespec times[2] = { {0, UTIME_OMIT}, {1700000000, 123456789} };
    char out[300], a[PATH_MAX], b[PATH_MAX];
    unsigned reads, checks;
    assert(!mkdir(dir, 0755));
    touch(dir, "Stable");
    assert(!utimensat(AT_FDCWD, dir, times, 0) && !stat(dir, &before));
    assert(dircache_enabled() && dircache_ttl_ms == 1000);
    assert(find(dir, "added", out) == 0);
    reads = dircache_stats.reads;
    checks = dircache_stats.checks;
    touch(dir, "ADDED");
    restore_time(dir, &before);
    assert(find(dir, "added", out) == 0 && find(dir, "stable", out) == 1);
    assert(dircache_stats.reads == reads && dircache_stats.checks == checks);
    madeira_dircache_changed();
    int notified = find(dir, "added", out);
    if (!original) assert(notified == 1 && !strcmp(out, "ADDED"));
    dircache_ttl_ms = 0;
    int zero = find(dir, "added", out);
    dircache_ttl_ms = 20;
    usleep(60000);
    int expired = find(dir, "added", out);
    printf("held mtime ns=%ld notified=%d zero=%d expired=%d\n",
           (long)before.st_mtimespec.tv_nsec, notified, zero, expired);
    if (original) {
        assert(!notified && !zero && !expired);
        times[1].tv_sec++;
        assert(!utimensat(AT_FDCWD, dir, times, 0));
        dircache_changed();
        assert(find(dir, "added", out) == 1 && !strcmp(out, "ADDED"));
        puts("ok   original stale negative reproduced, advancing mtime restores visibility");
        return;
    }
    assert(zero == 1 && expired == 1);
    snprintf(a, sizeof(a), "%s/ADDED", dir);
    snprintf(b, sizeof(b), "%s/Renamed", dir);
    assert(!rename(a, b));
    restore_time(dir, &before);
    dircache_changed();
    assert(!find(dir, "added", out) && find(dir, "renamed", out) == 1 && !strcmp(out, "Renamed"));
    dircache_ttl_ms = 0;
    snprintf(a, sizeof(a), "%s/RENAMED", dir);
    assert(!rename(b, a));
    restore_time(dir, &before);
    assert(find(dir, "renamed", out) == 1 && !strcmp(out, "RENAMED"));
    assert(!unlink(a));
    restore_time(dir, &before);
    assert(!find(dir, "renamed", out));
    touch(dir, "NewZero");
    restore_time(dir, &before);
    assert(find(dir, "stable", out) == 1);
    assert(find(dir, "newzero", out) == 1 && !strcmp(out, "NewZero"));
    dircache_ttl_ms = 20;
    touch(dir, "Late");
    rmf(dir, "NewZero");
    restore_time(dir, &before);
    usleep(60000);
    assert(!find(dir, "newzero", out) && find(dir, "late", out) == 1);
    rmf(dir, "Late");
    restore_time(dir, &before);
    madeira_dircache_changed();
    assert(!find(dir, "late", out));
    touch(dir, "AfterError");
    restore_time(dir, &before);
    dircache_changed();
    fail_after = 2;
    assert(find(dir, "aftererror", out) == -1);
    assert(find(dir, "aftererror", out) == 1 && !strcmp(out, "AfterError"));
    puts("ok   default hot hits, same-time create/delete/rename, zero TTL, expiry, partial read fallback");
    dircache_changed();
    repeat_entry = DIRCACHE_MAX_DIR_NAMES + 2;
    assert(find(dir, "duplicate", out) == -1 && repeat_entry == 1);
    repeat_entry = 0;
    dircache_changed();
    assert(find(dir, "aftererror", out) == 1);
    puts("ok   bounded oversized directory falls back, next notification recovers");
    dircache_ttl_ms = 1000;
}

static void *slow_reader(void *arg)
{
    char out[300];
    pause_eof = 1;
    assert(!find(arg, "new", out));
    return NULL;
}

static void late_reader(const char *dir, int notify)
{
    char out[300];
    pthread_t thread;
    struct stat before;
    assert(!mkdir(dir, 0755) && !stat(dir, &before));
    assert(!pthread_create(&thread, NULL, slow_reader, (void *)dir));
    pthread_mutex_lock(&gate);
    while (!paused) pthread_cond_wait(&signal_gate, &gate);
    touch(dir, "NEW");
    restore_time(dir, &before);
    if (notify) madeira_dircache_changed();
    assert(find(dir, "new", out) == 1);
    resume = 1;
    pthread_cond_signal(&signal_gate);
    pthread_mutex_unlock(&gate);
    assert(!pthread_join(thread, NULL));
    unsigned reads = dircache_stats.reads;
    assert(find(dir, "new", out) == 1 && !strcmp(out, "NEW"));
    assert(dircache_stats.reads == reads);
    paused = resume = 0;
    puts("ok   late reader cannot replace a newer snapshot");
}

static const char *base;
static int stop;

static void *reader(void *arg)
{
    char out[300];
    static const char *names[] = { "Stay.TXT", "stay.txt", "churn-1", "CHURN-2", "absent" };
    unsigned i;
    (void)arg;
    for (i = 0; !__atomic_load_n(&stop, __ATOMIC_ACQUIRE); i++)
    {
        const char *n = names[i % 5];
        int r = find(base, n, out);
        if (i % 5 < 2 && r != 1) { printf("FAIL thread: %s r=%d\n", n, r); __atomic_add_fetch(&fails, 1, __ATOMIC_RELAXED); }
        if (i % 5 == 4 && r != 0) { printf("FAIL thread: absent r=%d\n", r); __atomic_add_fetch(&fails, 1, __ATOMIC_RELAXED); }
        if (r == 1 && strcasecmp(out, n)) { printf("FAIL thread: %s -> %s\n", n, out); __atomic_add_fetch(&fails, 1, __ATOMIC_RELAXED); }
    }
    return NULL;
}

int main(int argc, char **argv)
{
    char out[300], out2[300], dir[PATH_MAX], sub[PATH_MAX];
    const char *t = argv[1];
    int i, r, rb;
    if (!strcmp(t, "disabled")) {
        assert(!dircache_enabled());
        return 0;
    }
    if (!strcmp(t, "zero")) {
        assert(dircache_enabled() && !dircache_ttl_ms);
        return 0;
    }
    snprintf(dir, sizeof(dir), "%s/Held", t);
    held_time(dir, argc > 2);
    if (argc > 2) return 0;
    snprintf(dir, sizeof(dir), "%s/Race", t);
    late_reader(dir, 0);
    snprintf(dir, sizeof(dir), "%s/NotifiedRace", t);
    late_reader(dir, 1);
    dircache_flush();  /* single-threaded again */
    memset(&dircache_stats, 0, sizeof(dircache_stats));
    dircache_ttl_ms = 60000;   /* only changes and explicit windows below expire entries */

    snprintf(dir, sizeof(dir), "%s/Game", t);
    mkdir(dir, 0755);
    touch(dir, "Foo.TXT"); touch(dir, "bar"); touch(dir, "Caf\xc3\xa9.vmt");
    snprintf(sub, sizeof(sub), "%s/Materials", dir);
    mkdir(sub, 0755);

    /* against brute force: hits in any case, misses, the reparse name */
    {
        static const char *q[] = { "Foo.TXT", "foo.txt", "FOO.TXT", "bar", "BAR", "materials", "MATERIALS",
                                   "caf\xc3\xa9.VMT", "CAF\xc3\x89.vmt", "missing", "foo.txt?", "fo", "Foo.TXTx", "." };
        for (i = 0; i < (int)(sizeof(q) / sizeof(q[0])); i++)
        {
            r = find(dir, q[i], out);
            rb = brute(dir, q[i], out2);
            if (r != rb || (r == 1 && strcmp(out, out2))) { printf("FAIL %s: cache %d '%s', scan %d '%s'\n", q[i], r, r == 1 ? out : "", rb, rb == 1 ? out2 : ""); fails++; }
        }
    }
    CHECK("one read for all of them", dircache_stats.reads == 1);

    /* another writer: unseen within the window, seen after a change report */
    touch(dir, "New.txt");
    CHECK("an outside create is not seen inside the window", find(dir, "new.txt", out) == 0);
    dircache_changed();
    CHECK("a reported change is seen at once", find(dir, "new.txt", out) == 1 && !strcmp(out, "New.txt"));
    rmf(dir, "New.txt");
    dircache_changed();
    CHECK("a reported delete is seen at once", find(dir, "NEW.TXT", out) == 0);

    /* a window of 0 checks the directory every time */
    dircache_ttl_ms = 0;
    touch(dir, "Later.bin");
    CHECK("window 0 sees an outside create", find(dir, "later.BIN", out) == 1 && !strcmp(out, "Later.bin"));
    {
        unsigned reads = dircache_stats.reads, checks = dircache_stats.checks;
        CHECK("window 0, unchanged: a check, no read", find(dir, "bar", out) == 1 && dircache_stats.reads == reads && dircache_stats.checks == checks + 1);
    }
    rmf(dir, "Later.bin");
    CHECK("window 0 sees an outside delete", find(dir, "later.bin", out) == 0);
    dircache_ttl_ms = 60000;

    /* a short window expires on its own */
    dircache_ttl_ms = 30;
    find(dir, "bar", out);
    touch(dir, "Late.dat");
    usleep(60 * 1000);
    CHECK("an expired window sees an outside create", find(dir, "late.dat", out) == 1);
    rmf(dir, "Late.dat");
    dircache_ttl_ms = 60000;

    /* the same path, now another directory */
    {
        char moved[PATH_MAX];
        snprintf(moved, sizeof(moved), "%s/Game-old", t);
        rename(dir, moved);
        mkdir(dir, 0755);
        touch(dir, "Other.cfg");
        dircache_changed();
        CHECK("a directory replaced under the same path is read again", find(dir, "other.cfg", out) == 1 && find(dir, "foo.txt", out) == 0);
    }

    /* left to the scan */
    {
        char locked[PATH_MAX], file[PATH_MAX];
        snprintf(locked, sizeof(locked), "%s/Locked", t);
        mkdir(locked, 0755);
        touch(locked, "x");
        chmod(locked, 0311);     /* searchable, not readable */
        r = find(locked, "X", out);
        CHECK("a directory that cannot be listed is left to the scan", geteuid() == 0 || r == -1);
        CHECK("and stays left to it", geteuid() == 0 || find(locked, "X", out) == -1);
        chmod(locked, 0755);
        snprintf(file, sizeof(file), "%s/Other.cfg", dir);
        CHECK("a file is not a directory", find(file, "a", out) == -1);
        snprintf(file, sizeof(file), "%s/nowhere", t);
        CHECK("a missing directory is left to the scan", find(file, "a", out) == -1);
    }

    /* past the limit the whole cache is dropped, and lookups still work */
    {
        char d2[PATH_MAX];
        unsigned flushes = dircache_stats.flushes;
        snprintf(d2, sizeof(d2), "%s/many", t);
        mkdir(d2, 0755);
        for (i = 0; i <= DIRCACHE_MAX_DIRS; i++)
        {
            char p[PATH_MAX];
            snprintf(p, sizeof(p), "%s/d%d", d2, i);
            mkdir(p, 0755);
            find(p, "nothing", out);
        }
        CHECK("a flush past the directory limit", dircache_stats.flushes == flushes + 1 && dircache_dirs <= DIRCACHE_MAX_DIRS);
        CHECK("lookups after a flush", find(dir, "OTHER.CFG", out) == 1);
    }

    /* threads: readers while a writer creates, deletes and reports */
    {
        pthread_t th[4];
        char churn[PATH_MAX];
        snprintf(churn, sizeof(churn), "%s/Churn", t);
        mkdir(churn, 0755);
        touch(churn, "Stay.TXT");
        base = churn;
        dircache_ttl_ms = 5;
        for (i = 0; i < 4; i++) assert(!pthread_create(&th[i], NULL, reader, NULL));
        for (i = 0; i < 3000; i++)
        {
            touch(churn, (i & 1) ? "churn-1" : "churn-2");
            dircache_changed();
            rmf(churn, (i & 1) ? "churn-2" : "churn-1");
            dircache_changed();
        }
        __atomic_store_n(&stop, 1, __ATOMIC_RELEASE);
        for (i = 0; i < 4; i++) assert(!pthread_join(th[i], NULL));
    }

    printf("stats: lookups %u found %u absent %u scanned %u checks %u reads %u flushes %u\n",
           dircache_stats.lookups, dircache_stats.found, dircache_stats.absent, dircache_stats.fallback,
           dircache_stats.checks, dircache_stats.reads, dircache_stats.flushes);
    printf(fails ? "FAIL %d runtime checks\n" : "ok   runtime checks\n", fails);
    return fails != 0;
}
'''

cc = shutil.which("clang") or shutil.which("cc")
if not cc:
    check("a C compiler", False)
else:
    with tempfile.TemporaryDirectory() as d:
        env = {k: v for k, v in os.environ.items() if not k.startswith("MADEIRA_DIRCACHE")}
        for version, text, args in (("original", old_cut, ["control"]), ("patched", cut, [])):
            (Path(d) / "cut.c").write_text(text)
            (Path(d) / "h.c").write_text(harness)
            exe = Path(d) / version
            res = subprocess.run([cc, "-O1", "-g", "-fsanitize=address,undefined", "-fno-sanitize-recover=all", "-Wall", "-Wno-unused-function",
                                  "-o", str(exe), str(Path(d) / "h.c"), "-lpthread"], capture_output=True, text=True)
            check(version + " harness compiles", res.returncode == 0)
            if res.returncode:
                print(res.stderr[-3000:])
            else:
                if version == "patched":
                    subprocess.run([str(exe), "disabled"], env=dict(env, MADEIRA_DIRCACHE="0"), check=True)
                    subprocess.run([str(exe), "zero"], env=dict(env, MADEIRA_DIRCACHE_TTL_MS="0"), check=True)
                work = Path(d) / (version + "-fs")
                work.mkdir()
                run = subprocess.run([str(exe), str(work), *args], env=env, capture_output=True, text=True, timeout=300)
                print(run.stdout, end="")
                if run.returncode:
                    print(run.stderr[-3000:])
                check(version + " runtime checks pass", run.returncode == 0)

sys.exit(0 if ok else 1)
