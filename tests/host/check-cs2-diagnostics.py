#!/usr/bin/env python3
"""Drive the real Wine window, DXMT frame mark, FG completion and log adapters."""
from pathlib import Path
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
#define UIApplicationWillResignActiveNotification @"inactive"
#define UIApplicationDidBecomeActiveNotification @"active"
#define WINIOS_WS_MINIMIZE 0x20000000
#define WINIOS_WS_VISIBLE 0x10000000
#define WINIOS_CENSUS_IMAGE 264
typedef void *HWND;
static double now = 100;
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
production = (source[source.index('static pthread_mutex_t diagLock'):source.index('int winios_cs2_current(')]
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
} }
'''
with tempfile.TemporaryDirectory(prefix='cs2-diag-') as folder:
    exe = Path(folder) / 'check'
    subprocess.run(['xcrun','clang','-fobjc-arc','-fsanitize=address,undefined','-I',native,
                    '-framework','Foundation','-framework','Metal','-framework','QuartzCore',
                    '-x','objective-c','-','-o',exe],input=prelude+production+main,text=True,check=True)
    result = subprocess.run([exe],text=True,capture_output=True)
    print(result.stderr)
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
