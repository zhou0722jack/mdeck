#!/usr/bin/env python3
"""Drive the real Wine window, DXMT frame mark, FG completion and log adapters."""
from pathlib import Path
import re
import os
import shutil
import subprocess
import tempfile

native = Path(__file__).resolve().parents[2] / 'app/Madeira/Winios'
source = (native / 'Winios.m').read_text()
fg = (native / 'MadeiraFrameGen.m').read_text()

prelude = r'''
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <QuartzCore/CAMetalLayer.h>
#include <mach/mach.h>
#include <assert.h>
#include <stdatomic.h>
#include <pthread.h>
#include "CS2Startup.h"
#include "CS2Diagnostics.h"
#include "../../../build/ntdll-unix/cs2_crash.h"
#define UIApplicationWillResignActiveNotification @"inactive"
#define UIApplicationDidBecomeActiveNotification @"active"
#define WINIOS_WS_MINIMIZE 0x20000000
#define WINIOS_WS_VISIBLE 0x10000000
#define WINIOS_CENSUS_IMAGE 264
typedef void *HWND;
static double now = 100;
#define CS2_CLOCK() ((uint64_t)(now*1e9))
#include "../../../build/ntdll-unix/cs2_crash.c"
#undef INC
#undef GET
#undef SET
static int reads, owner = 0x2cc, minimized, game;
static double winios_now_mono(void) { return now; }
static size_t os_proc_available_memory(void) { reads++; return 700UL << 20; }
static _Atomic uint64_t csSession;
static int winios_drv_census_owner(HWND h, unsigned *pid, unsigned *style) {
    *pid = 0x2d0; *style = WINIOS_WS_VISIBLE | (minimized ? WINIOS_WS_MINIMIZE : 0); return 1;
}
static int winios_drv_process_image(unsigned pid, char *out, unsigned cap) {
    snprintf(out, cap, "%s", game ? "d:\\private\\game\\bin\\win64\\cs2.exe" : "c:\\steam.exe");
    return 1;
}
static int winios_census_image(unsigned pid, char *out) {
    return winios_drv_process_image(pid, out, WINIOS_CENSUS_IMAGE);
}
static unsigned winios_drv_game_owner(HWND h, unsigned pid) { return owner; }
static NSDictionary *g_metal_layers;
static uint64_t csSerial;
static double csBegan;
static unsigned csLogs;
static atomic_int csPaused;
static atomic_uint csPendingThread;
static pthread_mutex_t csLock = PTHREAD_MUTEX_INITIALIZER;
static struct cs2_startup csWindows[16];
@interface MadeiraWindowMetalLayer : CAMetalLayer
@property uintptr_t madeiraHwnd;
@property uint64_t diagnosticSession, launchSession;
@property BOOL gameSubmitted;
@end
@implementation MadeiraWindowMetalLayer
- (BOOL)madeiraWindowHidden { return NO; }
@end
@interface MadeiraFGState : NSObject {
@public uint64_t diagnosticSession; unsigned epoch; int fgMode;
}
@end
@implementation MadeiraFGState @end
@interface Failed : NSObject @end
@implementation Failed
- (MTLCommandBufferStatus)status { return MTLCommandBufferStatusError; }
- (NSError *)error { return [NSError errorWithDomain:MTLCommandBufferErrorDomain
    code:MTLCommandBufferErrorOutOfMemory userInfo:@{NSLocalizedDescriptionKey:@"private"}]; }
@end
'''
unix = native / '../../../build/ntdll-unix'
vm = (unix/'virtual_ios.c').read_text()
proc = (unix/'process_ios.c').read_text()
loader = (unix/'loader_ios.c').read_text()
assert loader.index('cs2_debug(p->str, p->len)') < loader.index('ios_log_throttle_drop( p->str')
assert 'cs2_end_child(cs2_child_ticket[i], peb, (unsigned)status)' in proc
assert 'cs2_terminate((unsigned)exit_code)' in proc
assert 'CS_SECOND_CHANCE' in (unix/'thread_ios.c').read_text() and 'cs2_av_at' in (unix/'thread_ios.c').read_text()
assert 'cs2_note_thread_name' in (unix/'thread_ios.c').read_text()
# Build 154+ path: segv T0 -> prepare T1 after FEX reconstruct (PE->unix), plus source probes.
crash = (unix/'cs2_crash.c').read_text()
assert 'CS_USER_DISPATCH' in crash and 'cs2_probe_t0_segv' in crash and 'cs2_probe_t1_with_io' in crash
assert 'if (!candidate.image)' in crash and 'probe_pe_vmeta' in crash and 'cs2_vm_note' in crash
assert 'unixcall_ios_cs2_av_note' in crash
sig = (unix/'signal_arm64_ios.c').read_text()
assert 'CS_USER_DISPATCH' in sig and 'cs2_probe_t0_segv' in sig and 'cs2_peer_threads_probe' in sig
assert 'cs2_reclaim_check_pair' in sig and 'cs2_target_owner()' in sig
assert 'cs2_wine_image_range' in vm and 'cs2_vm_classify_pair' in vm and 'cs2_note_nocopy_overflow' in vm
assert 'CS_VM_DECOMMIT' in vm and 'CS_VM_DEAD_RECLAIM' in vm and 'CS_VM_MEM_RESET' in vm
root = Path(__file__).resolve().parents[2]
wine = Path(os.environ.get('WINE_SOURCE_DIR', root / 'wine'))
patch = root / 'build/windows-runtime/patches/0005-cs2-crash-user-dispatch.patch'
# CI checks run before build-wine.sh. Exercise the actual patch on disposable
# copies and require an exact reverse check for an already patched checkout.
with tempfile.TemporaryDirectory(prefix='cs2-pe-') as td:
    ntdll = Path(td) / 'dlls/ntdll'
    ntdll.mkdir(parents=True)
    for name in ('signal_arm64ec.c', 'unixlib.h'):
        shutil.copyfile(wine / 'dlls/ntdll' / name, ntdll / name)
    apply = ['git', 'apply']
    if subprocess.run(apply + ['--reverse', '--check', patch], cwd=td,
                      stderr=subprocess.DEVNULL).returncode:
        subprocess.check_call(apply + ['--check', patch], cwd=td)
        subprocess.check_call(apply + [patch], cwd=td)
    pe = (ntdll / 'signal_arm64ec.c').read_text()
    uh = (ntdll / 'unixlib.h').read_text()
assert 'WINE_UNIX_CALL( unix_ios_cs2_av_gate' in pe and 'unix_ios_cs2_av_gate' in uh
assert (pe.index('pResetToConsistentState) pResetToConsistentState') <
        pe.index('__atomic_load_n( gate, __ATOMIC_ACQUIRE )') <
        pe.index('struct ios_cs2_av_note_params note') < pe.index('note.version = 2') <
        pe.index('WINE_UNIX_CALL( unix_ios_cs2_av_note'))
assert 'unix_ios_cs2_av_note' in uh and 'ios_cs2_av_note_params' in uh
assert 'ios_wrap_14' in loader and 'unixcall_ios_cs2_av_note' in loader
assert 'ios_wrap_15' in loader and 'unixcall_ios_cs2_av_gate' in loader

# Offline production-linking C checks (runs on both Linux gcc and macOS clang).
cc = shutil.which('clang') or shutil.which('gcc') or 'cc'
off = Path(__file__).resolve().parent / 'cs2_refine_offline.c'
assert off.is_file(), off
with tempfile.TemporaryDirectory(prefix='cs2-offline-') as td:
    exe = os.path.join(td, 'cs2_refine_offline')
    subprocess.check_call([cc, '-O2', '-Wall', '-Wextra', '-Werror', str(off), '-lm', '-lpthread', '-o', exe])
    out = subprocess.check_output([exe], text=True)
    assert 'PASS cs2 refine offline' in out, out
    print(out.strip())

# Compile the mapper against Wine's real PE definitions and Madeira's cfg reader.
mapper = vm[vm.index('static NTSTATUS map_image_into_view('):vm.index(' *             get_mapping_info')]
assert mapper.index('ios_sc_render_handler_patch(') < mapper.rindex('ios_ignore_volatile_metadata(') < mapper.index('if ((ios_x64_image_nocopy_enabled()')
assert mapper.index('ios_ignore_volatile_metadata(') < mapper.index('/* no relocations are performed on non page-aligned binaries */')
assert 'OPERAND IS FULL WIDTH -> the LOAD lost the high half' not in sig
policy = vm[vm.index('enum ios_vmeta_mode {'):vm.index('/*****', vm.index('static void ios_ignore_volatile_metadata('))]
with tempfile.TemporaryDirectory(prefix='cs2-vmeta-') as td:
    Path(td, 'mapper.h').write_text(policy)
    exe = Path(td, 'vmeta')
    subprocess.run([cc, '-std=gnu11', '-O2', '-Wall', '-Wextra', '-Werror', '-Wno-unused-function',
                    '-fshort-wchar', '-I', td, '-isystem', wine / 'include',
                    off.with_name('vmeta_offline.c'), '-o', exe], check=True)
    result = subprocess.run([exe], cwd=td, text=True, capture_output=True, check=True)
    for name, action, mode in [('tier0.dll', 'cleared', 'default'), ('client.dll', 'kept', 'default'),
                               ('tier0.dll', 'kept', 'off'), ('client.dll', 'cleared', 'all'),
                               ('foo.dll', 'cleared', 'list')]:
        assert any(f'[fex-vmeta] {name} ' in line and f'(2 accesses, 1 ranges) {action}' in line
                   and f'policy={mode}' in line for line in result.stderr.splitlines()), result.stderr
    print(result.stdout.strip())

# Production virtual_ios.c nocopy table check: cross-session reclaim + priority eviction + image_range.
mapping = vm[vm.index('#define IOS_JIT_MAX_MAPPINGS'):vm.index('/* JIT pool head bump allocator')]
nocopy_body = vm[vm.index('    if (cs2_enabled() && cs2_thread_token()'):vm.index('    /* iOS: data sections were mapped MAP_PRIVATE')]
nocopy_test = r'''
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <limits.h>
static uint64_t g_nc_clock = 1000000000ull;
#define CS2_CLOCK() (g_nc_clock)
#include "cs2_crash.c"
''' + mapping + r'''
typedef unsigned short WCHAR;
typedef struct { unsigned Length; WCHAR *Buffer; } UNICODE_STRING;
typedef struct { void *Peb; struct { unsigned UniqueProcess, UniqueThread; } ClientId; } TEB;
static TEB fake_teb = { (void *)0x110b74000ull, { 0x2d0, 0x2d4 } };
static TEB *NtCurrentTeb(void) { return &fake_teb; }
static int ios_nt_name_has_basename(const UNICODE_STRING *u, const char *base) {
    unsigned n = u->Length / 2, m = (unsigned)strlen(base);
    if (n < m) return 0;
    if (n > m && u->Buffer[n - m - 1] != '\\' && u->Buffer[n - m - 1] != '/') return 0;
    for (unsigned i = 0; i < m; i++) {
        unsigned a = u->Buffer[n - m + i], b = (unsigned char)base[i];
        if ((a | 32) != (b | 32)) return 0;
    }
    return 1;
}
static void map_nocopy(const char *name, void *ptr, size_t total_size, unsigned stamp) {
    WCHAR w[128];
    unsigned len = (unsigned)strlen(name);
    for (unsigned i = 0; i < len; i++) w[i] = (WCHAR)name[i];
    UNICODE_STRING path = { 2 * len, w }, *nt_name = &path;
    ios_jit_mapping_count = 0;
    int ios_map_resource_view = 0;
    struct { struct { unsigned TimeDateStamp; } FileHeader; } header = { { stamp } }, *nt = &header;
''' + nocopy_body + r'''
}
int main(void) {
    void *peb = fake_teb.Peb;
    /* Session 1: fill all 128 nocopy slots with CS_OTHER_IMAGE (no delete_view!). */
    cs2_arm(1);
    cs2_bind(1, peb, 0x2d0, 0x2d4);
    for (unsigned i = 0; i < CS2_NOCOPY_MAX; i++)
        map_nocopy("d:\\game\\other.dll", (void *)(uintptr_t)(0x7300000000ull + (uint64_t)i * 0x100000ull), 0x40000, 0x100 + i);
    /* 129th CS_OTHER_IMAGE sets nocopy_overflow, but CS_RENDER MUST still evict an OTHER slot! */
    map_nocopy("d:\\game\\extra.dll", (void *)0x7390000000ull, 0x40000, 0x999);
    struct cs2_counts c;
    assert(cs2_snapshot_counts(1, &c) && c.nocopy_overflow == 1);
    map_nocopy("d:\\game\\rendersystemdx11.dll", (void *)0x73fa090000ull, 0x4b4000, 0xabcd1234);
    struct cs2_site rs = cs2_wine_site(1, 0x73fa090000ull + 0x4a74eu);
    assert(rs.image == CS_RENDER && rs.offset == 0x4a74eu && rs.stamp == 0xabcd1234u);
    uintptr_t rb = 0; size_t rsz = 0;
    assert(cs2_wine_image_range(1, CS_RENDER, &rb, &rsz) && rb == 0x73fa090000ull && rsz == 0x4b4000u);

    /* Session 2 (after cs2_arm(0) without delete_view!): stale session 1 slots must be reclaimed! */
    cs2_arm(0);
    cs2_arm(2);
    cs2_bind(2, peb, 0x2d0, 0x2d4);
    for (unsigned i = 0; i < CS2_NOCOPY_MAX - 1; i++)
        map_nocopy("d:\\game\\other2.dll", (void *)(uintptr_t)(0x7400000000ull + (uint64_t)i * 0x100000ull), 0x40000, 0x200 + i);
    map_nocopy("d:\\game\\rendersystemdx11.dll", (void *)0x74fa090000ull, 0x4b4000, 0xdeadbeef);
    assert(cs2_snapshot_counts(2, &c) && c.nocopy_overflow == 0);
    rs = cs2_wine_site(2, 0x74fa090000ull + 0x4a74eu);
    assert(rs.image == CS_RENDER && rs.offset == 0x4a74eu && rs.stamp == 0xdeadbeefu);
    assert(cs2_wine_site(1, 0x73fa090000ull + 0x4a74eu).image == CS_UNKNOWN);
    puts("PASS cs2 nocopy production slice: cross-session reclaim, priority eviction, image_range");
    return 0;
}
'''
with tempfile.TemporaryDirectory(prefix='cs2-nocopy-') as td:
    exe = os.path.join(td, 'cs2_nocopy_test')
    subprocess.run([cc, '-O2', '-Wall', '-Wextra', '-Werror', '-I', str(unix), '-x', 'c', '-', '-lpthread', '-o', exe],
                   input=nocopy_test, text=True, check=True)
    out = subprocess.check_output([exe], text=True)
    assert 'PASS cs2 nocopy production slice' in out, out
    print(out.strip())
mapping += r'''
typedef unsigned short WCHAR;
typedef struct { unsigned Length; WCHAR *Buffer; } UNICODE_STRING;
typedef struct { void *Peb; struct { unsigned UniqueProcess,UniqueThread; } ClientId; } TEB;
static TEB fake = {(void *)7,{0x2d0,0x2cc}};
static TEB *NtCurrentTeb(void){ return &fake; }
#define HandleToULong(x) (x)
#define IOS_CHILD_PATH 260
#define IOS_CHILD_SLOTS 4
static struct { char name[64],path[260]; double started; int used,noted; void *peb; } ios_child_slots[4];
static pthread_mutex_t ios_child_lock=PTHREAD_MUTEX_INITIALIZER;
static int ios_child_untracked,ios_child_slot_current;
static double ios_child_now(void){return now;}
''' + proc[proc.index('static uint64_t cs2_child_ticket'):proc.index('static double ios_child_now(')] + proc[proc.index('static void ios_child_path_text'):proc.index('static void ios_child_slot_release')] + r'''
static void boot(const char *path) {
    WCHAR w[300]; for(unsigned i=0;i<strlen(path);i++) w[i]=path[i];
    memset(ios_child_slots,0,sizeof ios_child_slots);
    ios_child_slot_current=ios_child_slot_take(&(UNICODE_STRING){2*strlen(path),w});
    ios_child_slots[0].peb=fake.Peb;
    ios_cs2_child_boot();
}
''' + vm[vm.index('static int ios_nt_name_has_basename('):vm.index('/* Called by map_image_into_view before the section protections:')] + r'''
static void mapped(const char *name,unsigned version) {
    WCHAR w[100]; for(unsigned i=0;i<strlen(name);i++) w[i]=name[i];
    UNICODE_STRING path={2*strlen(name),w},*nt_name=&path;
    void *ptr=(void *)0x123400000ull;
    size_t total_size=0x600000;
    ios_jit_mappings[0]=(struct ios_jit_mapping){.pe_base=ptr,.size=0x600000,.map_peb=fake.Peb};
    ios_jit_mapping_count=1;
    int ios_map_resource_view=0;
    struct {struct {unsigned TimeDateStamp;} FileHeader;} header={{version}},*nt=&header;
''' + vm[vm.index('    if (cs2_enabled() && cs2_thread_token()'):vm.index('    /* iOS: data sections were mapped MAP_PRIVATE')] + '\n}\n'
production = (mapping + source[source.index('static pthread_mutex_t diagLock'):source.index('int winios_cs2_current(')]
              + source[source.index('uint64_t cs2_diag_token('):source.index('@implementation MadeiraWindowMetalLayer')]
              + source[source.index('#define MADEIRA_FRAME_RING'):source.index('/* Up to `max` frame intervals')]
              + fg[fg.index('static void noteFG('):fg.index('static void freeNV12Pool(')])
main = r'''
void madeira_fsr_note_present_size(uint32_t w, uint32_t h) {}
void madeira_proc_qos_note_present(uint32_t w, uint32_t h) {}
int main(void) { @autoreleasepool {
    setenv("MADEIRA_FRAME_TIMES", "0", 1);
    HWND h = (HWND)0x200d4;
    MadeiraWindowMetalLayer *layer = [MadeiraWindowMetalLayer layer];
    layer.madeiraHwnd = (uintptr_t)h;
    layer.drawableSize = CGSizeMake(1920, 1080);
    g_metal_layers = @{@((uintptr_t)h): layer};
    game = 1;
    winios_cs2_begin(1, 0);
    csWindow(h,0,0,1280,720,1);
    madeira_frame_mark((__bridge void *)layer);
    winios_cs2_diag_tick();
    winios_cs2_diag_end(1,1);
    assert(!reads && !diagSession && !diag.changes);
    winios_cs2_begin(1,1);
    uint64_t token = diagSession;
    layer.launchSession = layer.diagnosticSession = token;
    game = 0;
    csWindow(h,0,0,1280,720,1);
    game = 1; owner = 0;
    csWindow(h,0,0,1280,720,1);
    cs2_diag_pressure(1);
    madeira_frame_mark((__bridge void *)layer);
    winios_cs2_diag_tick();
    assert(!reads && !diag.submits && !cs2_diag_token(layer) && !diag.lastPressure);
    owner = 0x2cc; minimized = 1;
    csWindow(h,-32000,-32000,160,32,0);
    assert(cs2_diag_token(layer) == token);
    winios_cs2_diag_tick();
    winios_cs2_begin(0,0); // first-frame UI handed off
    assert(!csSession && diagSession == token);
    minimized = 0;
    for (int i=0; i<10000; i++) {
        now = 100.0 + i/10000.0;
        csWindow(h,0,0,1280,720,1);
        madeira_frame_mark((__bridge void *)layer);
        winios_cs2_diag_tick();
    }
    assert(reads == 1 && diag.changes == 2 && diag.submits == 10000);
    now = 101;
    MadeiraFGState *s = [MadeiraFGState new];
    s->diagnosticSession = token; s->epoch = 2; s->fgMode = 2;
    noteFG(s,CS2_SETUP);
    cs2_diag_pressure(1); cs2_diag_pressure(2); cs2_diag_pressure(3); cs2_diag_pressure(0);
    noteFG(s,CS2_RELEASE_MEMORY);
    now = 101.25; s->epoch++;
    noteFG(s,CS2_SETUP);
    noteCommandError(s,(id)[Failed new]);
    winios_cs2_diag_tick();
    assert(reads == 2);
    now = 104; winios_cs2_diag_tick();
    assert(diag.stalled);
    now = 105; madeira_frame_mark((__bridge void *)layer);
    winios_cs2_diag_tick();
    assert(!diag.stalled && reads == 4);
    diagDestroy(token,(uintptr_t)h);
    assert(!cs2_diag_token(layer));
    now = 105.1; winios_cs2_diag_end(1,0xc0000005);
    winios_cs2_diag_end(0,0);
    assert(!diagSession && !diag.submits && reads == 5);
    winios_cs2_begin(1,1);
    csWindow(h,0,0,1280,720,1);
    noteCommandError(s,(id)[Failed new]);
    madeira_frame_mark((__bridge void *)layer);
    diagDestroy(token,(uintptr_t)h);
    assert(!diag.errors && !diag.submits && !diag.closed && !diag.setups);
    layer.diagnosticSession = diagSession;
    madeira_frame_mark((__bridge void *)layer);
    assert(diag.submits == 1);
    assert(!strcmp(diagMetalClass(MTLCommandBufferErrorTimeout), "timeout"));
    assert(!strcmp(diagMetalClass(MTLCommandBufferErrorPageFault), "page_fault"));
    assert(!strcmp(diagMetalClass(MTLCommandBufferErrorInvalidResource), "invalid_resource"));
    assert(!strcmp(diagMetalClass(-1), "other"));
    cs2_diag_fg(diagSession,CS2_TEXTURE_NIL,0,0);
    cs2_diag_fg(diagSession,CS2_SETUP_FAILED,5,2);
    winios_cs2_diag_end(0,0);
    winios_cs2_begin(1,0);
    csWindow(h,0,0,1280,720,1);
    winios_cs2_diag_tick();
    assert(!diagSession && reads == 6);
    const char *render="wine: Unhandled page fault on read access to 0000000000000008 at address 000000012344A74E (thread 02ec), starting debugger...\n";
    const char *tier="wine: Unhandled page fault on write access to 0000000000000000 at address 000000012345693F (thread 02ec), starting debugger...\n";
    const char *config="I 2CC FEX: TSO config tso=true halfbar=false vector=true memcpyset=false rev=ml513\n";
    unsigned av=0xc0000005;
    cs2_debug(render,strlen(render));
    uint64_t old=0;
    for(int i=0;i<12;i++){
        now+=10; winios_cs2_begin(1,2);
        uint64_t t=diagSession;
        boot("C:\\Steam\\steamwebhelper.exe");
        boot("D:\\other\\cs2.exe");
        cs2_debug(tier,strlen(tier));cs2_terminate(av);winios_cs2_diag_tick();
        assert(!cs2_target_pid());
        boot("D:\\Private\\Game\\bin\\win64\\CS2.exe");
        assert(cs2_target_pid()==0x2d0);
        cs2_debug(config,strlen(config));
        cs2_leave();
        cs2_enter((void *)9,0x2d0,0x2ec);
        cs2_alloc_failed(0xc0000017);cs2_debug(tier,strlen(tier));cs2_terminate(av);
        cs2_end_child(t,(void *)9,av);
        cs2_enter(fake.Peb,0x2d0,0x2ec);
        cs2_gpu_complete(old,1,99999);
        struct cs2_counts counts;
        assert(cs2_snapshot_counts(t,&counts) && !counts.faults && !counts.completed && !counts.term_tid &&
               !counts.exit_seen && !counts.failed[CS_NO_MEMORY] && counts.tso==21);
        mapped(i==1?"d:\\private\\Tier0.DLL":i==2?"steamclient64.dll":"RenderSystemDX11.dll",i==4?0xabcd:0xabcd+i);
        if (i==11) ios_jit_mappings[0].cs2_token=old;
        layer.diagnosticSession=layer.launchSession=t;
        csWindow(h,0,0,1280,720,1);
        cs2_diag_pressure(1); cs2_diag_fg(t,CS2_TEXTURE_NIL,0,0);
        atomic_store(&crashFocus,1);atomic_store(&crashCapture,1);
        winios_cs2_diag_tick();
        if (!i) {
            for(int j=0;j<10000;j++){
                cs2_alloc_failed(0xc0000018);
                madeira_frame_mark((__bridge void *)layer);
                winios_cs2_diag_tick();
            }
            cs2_alloc_failed(0xc0000017);cs2_alloc_failed(0xc000012d);cs2_alloc_failed(0xc000009a);
            for(unsigned k=0;k<4;k++)cs2_graphics(k,0,0);
            cs2_graphics(4,1500ull<<20,1200ull<<20);
            old=cs2_gpu_commit();cs2_gpu_commit();cs2_gpu_complete(t,1,782);
            for(int j=0;j<33;j++) {
                now+=1;
                if(j>5) madeira_frame_mark((__bridge void *)layer);
                winios_cs2_diag_tick();
            }
            now+=.012;madeira_frame_mark((__bridge void *)layer);
            now+=.023;madeira_frame_mark((__bridge void *)layer);
            now+=.042;madeira_frame_mark((__bridge void *)layer);
            now+=.075;madeira_frame_mark((__bridge void *)layer);
            now+=.140;madeira_frame_mark((__bridge void *)layer);
        }
        cs2_debug(render,strlen(render)-2);
        cs2_debug("NOT self private",16);
        if(i==3) { cs2_av(0,0,0);cs2_av(3,0,0); }
        else if(i==4) cs2_av(CS_SECOND_CHANCE,0x12344a74f,8);
        else if(i!=5 && i!=9) cs2_debug(i==1?tier:render,strlen(i==1?tier:render));
        if(i==6) cs2_debug(tier,strlen(tier));
        if(i==10) cs2_av(CS_SECOND_CHANCE,0x12344a74e,0);
        if(i==7) cs2_enter(fake.Peb,0x2d0,0x444);
        if(i==8) now+=20;
        unsigned status=i==3?0:av;
        cs2_terminate(status);
        if(i!=9) cs2_end_child(t,fake.Peb,status);
        if(!i) {
            cs2_gpu_complete(t,1,99999);
            cs2_debug(tier,strlen(tier));
            assert(cs2_snapshot_counts(t,&counts) && counts.completed==1 && counts.faults==1);
        }
        now+=1;winios_cs2_diag_tick();
        winios_cs2_diag_end(i!=9,status);winios_cs2_diag_end(1,av);
        assert(!cs2_enabled());
    }
} }
'''
if not shutil.which('xcrun'):
    print("SKIP Objective-C Winios/Metal adapter suite (xcrun not available on this host)")
    raise SystemExit(0)

with tempfile.TemporaryDirectory(prefix='cs2-diag-') as folder:
    exe = Path(folder) / 'check'
    subprocess.run(['xcrun','clang','-fobjc-arc','-fsanitize=address,undefined','-I',native,
                    '-framework','Foundation','-framework','Metal','-framework','QuartzCore',
                    '-x','objective-c','-','-o',exe],input=prelude+production+main,text=True,check=True)
    result = subprocess.run([exe],text=True,capture_output=True)
    if result.returncode: print(result.stderr)
    result.check_returncode()
    logs = [line for line in result.stderr.splitlines() if line.startswith('[cs2-diag]')]
    assert len(logs) == 16 and 'private' not in result.stderr
    assert sum('enabled=1 app=730' in line for line in logs) == 2
    for field in ('pid=2d0 owner_tid=2cc', 'min=1', 'min=0', 'submits=10000', 'stall ', 'resumed ',
                  'pressure=0 warnings=1 warn=1 critical=1', 'setup=2', 'release_memory=1', 'class=out_of_memory',
                  'closed=1', 'exit status=0xC0000005 exit_tid=unknown','end status=unknown',
                  'texture_nil=1 cb_errors=0', 'setup_fail=1'):
        assert any(field in line for line in logs), field
    print("PASS real adapters, disabled, Steam and unknown owner ignored, handoff, throttling, stall, FG, exit and reentry")
    lines=[s for s in result.stderr.splitlines() if s.startswith('[cs2-crash]')]
    summaries=[s for s in lines if ' summary ' in s]
    assert len(summaries)==12 and sum('enabled=1' in x for x in lines)==12
    assert [re.search('signature=([^ ]+)',x)[1] for x in summaries]==[
        'render-candidate','tier0-candidate','other-module','unknown','render-other-rva',*(['unknown']*5),
        'different-version','unknown']
    assert 'previous_host_id=different' in summaries[10] and 'module=unknown' in summaries[11]
    assert 'result=normal' in summaries[3] and 'result=end-unknown' in summaries[9]
    assert 'exception_tid=2ec access=read' in summaries[0] and 'owner_tid=2cc' in summaries[0]
    assert 'wine-second-chance' in summaries[4] and 'fault_count=2' in summaries[6]
    assert 'pe_stamp_size=0000ABCD-600000' in summaries[0] and 'overwritten=10' in summaries[0], summaries[0]
    first=lines[:lines.index(summaries[0])]
    times=[float(re.search(r'history t=([\d.]+)',s)[1]) for s in first if ' history ' in s]
    assert len(times)==25 and times==sorted(times) and times[-1]-times[0]<=25
    assert sum(' heartbeat ' in s for s in first)<=8
    for key in ('stall t=', 'resumed t=', 'bins=1,1,1,1,1 max_ms=140.00','dxgi_queries=1 budget_mib=1500 usage_mib=1200',
                'gpu_commit=2 gpu_done=1 queue=1 peak=2 gpu_max_us=782', 'focus=1 capture=1', 'raised=1 handled=1',
                'buffer_nil=1 texture_nil=1 map_null=1 map_error=1 gpu_error=1 conflict=10000 no_memory=1 commit_limit=1 resources=1',
                'kind=no_memory total=1','fex_tso=1 halfbar=0 vector=1 memcpyset=0'):
        assert any(key in x for x in lines), key
    for excluded in ('12344a74','12345693','private','steamclient','not self','hwnd','client=','stack','password','token=','\\'):
        assert all(excluded not in x.lower() for x in lines)
    print(*summaries[:2],sep='\n')
    print("PASS Wine child, stamped DLLs, AV attribution, foreign threads, stale GPU, bounded timeline, privacy and counters")
