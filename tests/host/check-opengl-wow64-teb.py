#!/usr/bin/env python3
"""Exercise the patched OpenGL TEB conversion with real high-address storage."""
from pathlib import Path
import os
import re
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
patch = ROOT / 'build/ntdll-unix/patches/0001-opengl-wow64-teb-host-pointer.patch'
assert 'bash "$BUILD_DIR/apply-patches.sh"' in (ROOT / 'build/ntdll-unix/build.sh').read_text()
assert 'ntdll-unix' not in (ROOT / 'build/windows-runtime/apply-patches.sh').read_text()
subprocess.run(['git', '-C', str(ROOT / 'wine'), 'apply', '--check', str(patch)], check=True)
source = subprocess.check_output(['git', '-C', str(ROOT / 'wine'), 'show',
                                  'HEAD:dlls/opengl32/unix_private.h'], text=True)
lines = source.splitlines(keepends=True)
result, cursor = [], 0
diff = patch.read_text().splitlines(keepends=True)
i = 0
while i < len(diff) and not diff[i].startswith('@@'):
    i += 1
assert i < len(diff), 'patch missing hunk header'
while i < len(diff):
    match = re.match(r'@@ -(\d+)(?:,\d+)? \+\d+(?:,\d+)? @@', diff[i])
    assert match
    start = int(match[1]) - 1
    result += lines[cursor:start]
    cursor = start
    i += 1
    while i < len(diff) and not diff[i].startswith('@@'):
        line = diff[i]
        if line[0] in ' -':
            assert lines[cursor] == line[1:]
            cursor += 1
        if line[0] in ' +':
            result.append(line[1:])
        i += 1
result += lines[cursor:]
patched = ''.join(result)

def function(text, signature):
    start = text.index(signature)
    end = text.index('\n}', start) + 2
    return text[start:end]

helper = '#define get_teb64( teb32 ) get_teb64_from( (teb32), __func__ )\n' + function(patched, 'static inline TEB *get_teb64_from(')
old = function(source, 'static inline TEB *get_teb64_from(').replace('get_teb64_from(', 'old_get_teb64_from(')
wgl = (ROOT / 'wine/dlls/opengl32/unix_wgl.c').read_text()
attach = function(wgl, 'NTSTATUS thread_attach(')
wow = function(wgl, 'NTSTATUS wow64_thread_attach(')
assert '/* 0fdc */' in (ROOT / 'wine/include/winternl.h').read_text()

program = r'''
#define _GNU_SOURCE
#include <stdint.h>
#include <stddef.h>
#include <stdlib.h>
#include <assert.h>
#include <signal.h>
#include <sys/mman.h>
#include <sys/resource.h>
#include <sys/wait.h>
#include <unistd.h>
#include <stdio.h>
#ifndef MAP_ANON
#define MAP_ANON MAP_ANONYMOUS
#endif
typedef uint32_t ULONG;
typedef uintptr_t ULONG_PTR;
typedef int NTSTATUS;
#define STATUS_SUCCESS 0
#define ULongToPtr(p) ((void *)(uintptr_t)(ULONG)(p))
typedef struct { void *glTable; } TEB;
typedef struct { unsigned char reserved[0xfdc]; int32_t WowTebOffset; } TEB32;
_Static_assert(offsetof(TEB32,WowTebOffset)==0xfdc,"offset from the device fault");
/* Keep the weak declarations visible at the call site. Provide the
 * driver's telemetry symbols below, as required by the Darwin linker. */
extern unsigned int madeira_gl_wow64_calls __attribute__((weak));
extern void madeira_gl_count_call( const char *thunk ) __attribute__((weak));
static uintptr_t window;
static int null_opengl_funcs;
static void *ios_wow_host_ptr(ULONG p) { return p ? (void *)(window+p) : NULL; }
''' + helper + '\n' + attach + '\n' + wow + '\n' + old + r'''
unsigned int madeira_gl_wow64_calls;
static unsigned int thunk_calls;
void madeira_gl_count_call(const char *thunk) { assert(thunk && *thunk); thunk_calls++; }
int main(void) {
    struct rlimit limit={0,0};setrlimit(RLIMIT_CORE,&limit);
    unsigned char *storage=mmap(NULL,0x10000,PROT_READ|PROT_WRITE,MAP_PRIVATE|MAP_ANON,-1,0);
    assert(storage!=MAP_FAILED && (uintptr_t)storage>UINT32_MAX);
    TEB *teb64=(TEB *)(storage+0x2000);
    TEB32 *teb32=(TEB32 *)(storage+0x4000);
    teb32->WowTebOffset=-0x2000;
    window=(uintptr_t)teb32-0x302000;
#ifdef WINE_IOS
    assert(get_teb64((uintptr_t)teb32)==teb64); /* already-relocated outer args */
    assert(get_teb64(0x302000)==teb64);         /* embedded guest PTR32 */
    assert(wow64_thread_attach(teb32)==0 && teb64->glTable==&null_opengl_funcs);
    teb32->WowTebOffset=0x2000;
    assert(get_teb64(0x302000)==(TEB *)((char *)teb32+0x2000));
    teb32->WowTebOffset=-0x2000;
    assert(madeira_gl_wow64_calls == 4 && thunk_calls == 4);
    /* The truncated address, translated twice, may land on a readable
     * mapping on macOS. Use another guest window whose double translation
     * lands in our own protected page. Check both valid paths there too. */
    const size_t page = (size_t)sysconf(_SC_PAGESIZE);
    assert(page && page <= 0x4000 && !(0xc000 % page));
    if ((ULONG)(uintptr_t)teb32 <= 0x8000) {
        teb32 = (TEB32 *)(storage+0x8000);
        teb32->WowTebOffset=-0x6000;
    }
    unsigned char *guard = storage + ((ULONG)(uintptr_t)teb32 == 0x4000 ? 0x4000 : 0xc000);
    assert(!mprotect(guard, 0x4000, PROT_NONE));
    window = (uintptr_t)guard - (ULONG)(uintptr_t)teb32;
    assert(ios_wow_host_ptr((ULONG)(uintptr_t)teb32) == guard);
    assert(get_teb64((uintptr_t)teb32) == teb64);
    assert(get_teb64((ULONG)((uintptr_t)teb32-window)) == teb64);
    pid_t child=fork();assert(child>=0);
    if(!child) { volatile TEB *p=old_get_teb64_from((ULONG)(uintptr_t)teb32, __func__);(void)p;_exit(0); }
    int status=0;assert(waitpid(child,&status,0)==child && WIFSIGNALED(status));
    assert(WTERMSIG(status)==SIGSEGV || WTERMSIG(status)==SIGBUS);
    puts("PASS: real high-host and embedded guest TEB pointers resolve once; signed offsets and thread_attach work; old code faults");
#else
    /* Without iOS relocation the helper retains the original zero-extension. */
    (void)teb64;(void)ios_wow_host_ptr;(void)old_get_teb64_from;
    puts("PASS: non-iOS helper compiles with unchanged ULongToPtr path");
#endif
    assert(munmap(storage,0x10000)==0);
}
'''
compiler = ['xcrun', 'clang'] if shutil.which('xcrun') else [os.environ.get('CC', 'clang')]
with tempfile.TemporaryDirectory(prefix='mdeck-wgl-teb-') as tmp:
    file = Path(tmp) / 'check.c'
    file.write_text(program)
    for flags in [['-DWINE_IOS=1'], ['-Wno-unused-parameter']]:
        binary = Path(tmp) / 'check'
        subprocess.run([*compiler, '-O0', '-Wall', '-Wextra', '-Werror', *flags,
                        str(file), '-o', str(binary)], check=True)
        subprocess.run([str(binary)], check=True)
print('Host pointer-conversion regression only; no Steam, IPA or physical-device acceptance.')
