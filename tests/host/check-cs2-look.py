#!/usr/bin/env python3
"""Run production Wine sampler, bridge, event queue and Swift motion on a fake clock."""
from pathlib import Path
import os, shutil, subprocess, tempfile

root = Path(__file__).resolve().parents[2]
app = root / 'app/Madeira'
w = (app/'Winios/Winios.m').read_text()
d = (root/'build/win32u-unix/driver_ios.c').read_text()
swift = (app/'HardwareInput.swift').read_text()
def section(s,a,b):
    return s[s.index(a):s.index(b,s.index(a))]

c = r'''
#include "CS2Startup.h"
#include "CS2Look.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef void *HWND;
typedef unsigned DWORD;
typedef int BOOL;
typedef struct {int left,top,right,bottom;} RECT;
struct window_rects { RECT client; };
typedef struct { unsigned cbSize; HWND hwndActive, hwndFocus; int flags; } GUITHREADINFO;
typedef struct { unsigned cbSize; int flags; HWND hCursor; } CURSORINFO;
enum { FALSE, TRUE, GUI_INMENUMODE=1, GUI_INMOVESIZE=2, GUI_POPUPMENUMODE=4,
       GUI_SYSTEMMENUMODE=8, CURSOR_SHOWING=1, WS_MINIMIZE=1, GWL_STYLE, GA_ROOT,
       MDT_DEFAULT, COORDS_SCREEN, MAX_PATH=260, MOUSEEVENTF_MOVE=1 };
static double now=10;
static double winios_now_mono(void) {return now;}
static double CACurrentMediaTime(void) {return now;}
static _Atomic uint64_t diagSession;
static atomic_int diagFlags, crashFocus, crashCapture;
static unsigned cs2_target_pid(void){return 0;}
static HWND window=(HWND)0x6014c;
static int menu, hidden, nullCursor, pinned, focus=1, valid=1, minimized, game=1;
static unsigned pid=0x2d0;
static unsigned RtlGetLastWin32Error(void){return 42;}
static void RtlSetLastWin32Error(unsigned x){assert(x==42);}
static HWND NtUserGetForegroundWindow(void){return window;}
static unsigned get_window_thread(HWND h, DWORD *p){*p=pid;return 123;}
static unsigned wine_server_user_handle(HWND h){return (unsigned)(uintptr_t)h;}
static unsigned winios_drv_game_owner(HWND h,unsigned p){return valid?123:0;}
static int is_window_visible(HWND h){return 1;}
static int get_window_long(HWND h,int k){return minimized;}
static int NtUserGetGUIThreadInfo(unsigned t,GUITHREADINFO *i){
    i->hwndActive=window;i->hwndFocus=focus?window:NULL;i->flags=menu;return 1;
}
static HWND NtUserGetAncestor(HWND h,int k){return h;}
static int get_thread_dpi(void){return 96;}
static RECT get_virtual_screen_rect(int dpi, int mode){return (RECT){0,0,1280,720};}
static int get_window_rects(HWND h,int k,struct window_rects *r,int dpi){
    r->client=get_virtual_screen_rect(96,0);return 1;
}
static int winios_drv_process_image(unsigned p,char *s,unsigned n){
    snprintf(s,n,"%s",game?"d:\\cs\\game\\bin\\win64\\cs2.exe":"c:\\steam.exe");return 1;
}
static int NtUserGetCursorInfo(CURSORINFO *i){
    i->flags=!hidden;i->hCursor=nullCursor?NULL:(HWND)1;return 1;
}
static int NtUserGetClipCursor(RECT *r){
    *r=pinned?(RECT){640,360,641,361}:get_virtual_screen_rect(96,0);return 1;
}
/* Drive the production GDI decoder with monochrome, color and partial reads. */
typedef HWND HCURSOR;
typedef void *HDC;
typedef uintptr_t UINT_PTR;
typedef struct {void *hbmColor,*hbmMask;unsigned xHotspot,yHotspot;} ICONINFO;
typedef struct {int bmWidth,bmHeight;} BITMAP;
typedef struct {int biSize,biWidth,biHeight,biPlanes,biBitCount,biCompression;} BITMAPINFOHEADER;
typedef struct {BITMAPINFOHEADER bmiHeader;} BITMAPINFO;
typedef unsigned RGBQUAD;
enum {BI_RGB=0,DIB_RGB_COLORS=0};
static int mono, alpha, opaque, partial, invert, shown, uploads;
static int winios_desktop_mode(void){return 1;}
static int winios_direct_cursor_on(void){return 0;}
static void winios_cursor_show(int s){shown=s;}
static void winios_cursor_set(unsigned id,int w,int h,int x,int y,const void *bgra){uploads++;}
static void (*winios_pDestroyCursorIcon)(HCURSOR);
#define winios_direct_cursor_set winios_cursor_set
#define winios_direct_cursor_show winios_cursor_show
#define NtUserGetIconInfo(c,p,...) (*(p)=(ICONINFO){mono?NULL:(void*)1,(void*)2},1)
#define NtGdiCreateCompatibleDC(x) ((HDC)1)
#define NtGdiDeleteObjectApp(x) ((void)0)
#define NtGdiExtGetObjectW(h,n,b) (*(b)=(BITMAP){32,mono?64:32},1)
#define dprintf(...) ((void)0)
static int NtGdiGetDIBitsInternal(HDC dc,void *bitmap,int start,int h,unsigned *dst,...){
    memset(dst,0,h*32*4);
    if(bitmap==(void*)1)dst[1023]=alpha?0x01000000:invert?0xffffff:0;
    else {
        memset(dst,255,32*32*4);
        if(opaque) dst[1023]=0;
        if(mono && invert) dst[2047]=0xffffff;
    }
    return partial?h-1:h;
}
static void ios_refresh_reader(HWND hwnd){assert(hwnd==window);}
''' + section(d,'static pthread_mutex_t cursor_image_lock','static int winios_desktop_mode(void)\n{') + r'''
''' + section(w,'static pthread_mutex_t lookLock','static _Atomic(uintptr_t) g_restore_foreground') + r'''
static void lookCursor(int mode){lookOverride=mode;}
''' + section(d,'extern unsigned long long winios_look_probe','/* pProcessEvents: runs') + r'''
static unsigned moves, keys, lastFlags;
static int total;
static void winios_drv_post_text(unsigned s,unsigned short vk,int shift){}
static void winios_drv_post_key(unsigned short vk,unsigned flags){keys++;}
static void winios_drv_post_mouse(int x,int y,unsigned flags,unsigned data,HWND h){
    assert(!data);moves++;total+=x;lastFlags=flags;
}
int winios_drv_post_look(unsigned epoch,int x,int y){
    assert(epoch && epoch==lookEpoch);
    winios_drv_post_mouse(x,y,MOUSEEVENTF_MOVE,0,NULL);return 1;
}
''' + section(w,'#define WINIOS_RING_SIZE','static void winios_game_cursor_touch(int x, int y);') + section(w,'void winios_look_move(', '\n}') + '\n}\n' + section(w,'void winios_post_key(int vk, int down)', 'BOOL winios_pProcessEvents(__unused') + r'''
static unsigned poll(void){now+=.061;ios_look_poll();return winios_look_poll(1,1,1);}
static void center(void){winios_look_signal(pid,0x6014c,-1,1,640,360);}
int main(void){
    assert(!poll());
    winios_look_session(1);
    assert(!poll() && lookOverride==-1);
    winios_q_push_ev(0,1279,138,0x8001,0);
    winios_q_push_ev(0,0,402,0x8001,0);
    winios_drain_input();
    assert(moves==2 && lastFlags==0x8001 && total==1279);
    moves=total=0;
    // Restored visible window, hover, raw reader or fullscreen alone cannot lock.
    winios_look_signal(pid,0x6014c,1,0,0,0);
    assert(!poll() && look.raw==1);
    for(int i=0;i<13;i++) assert(!poll());
    assert(!look.raw);
    hidden=1;
    assert(!poll() && !poll() && !poll());
    winios_look_signal(999,0x6014c,1,0,0,0);
    winios_look_signal(pid,123,1,0,0,0);
    assert(!poll());
    center();assert(!poll());center();
    unsigned e=poll();assert(e && lookOverride==1);
    for(int i=0;i<500;i++)winios_look_move(e,7,0,1);
    winios_drain_input();assert(total==3500 && lastFlags==1);
    winios_look_move(e,99,0,0);
    winios_post_key(27,1);assert(!poll());winios_drain_input();
    assert(total==3500 && keys==1 && lookOverride==-1);
    winios_look_choice(0);assert(poll());
    hidden=0;assert(!poll());pinned=nullCursor=1;
    assert(!poll() && !poll() && poll());
    assert(!winios_look_poll(0,1,1) && lookOverride==-1);
    assert(!winios_look_poll(1,0,1));
    e=poll();assert(e);
    winios_look_move(e,999,0,0);pid++;winios_drain_input();assert(total==3500);
    assert(!poll());pid--;pinned=nullCursor=0;
    assert(!poll());winios_look_choice(1);e=poll();assert(e);
    center();center();winios_look_signal(pid,0x6014c,1,0,0,0);
    assert(poll()==e && look.centered && look.raw && !look.hidden);
    focus=0;assert(!poll());focus=1;assert(!poll());
    for(int i=0;i<4;i++){
        winios_look_choice(1);assert(poll());
        if(i==0)menu=1;if(i==1)valid=0;if(i==2)minimized=1;if(i==3)game=0;
        assert(!poll());winios_look_choice(1);assert(!poll());
        menu=minimized=0;valid=game=1;assert(!poll());
    }
    hidden=1;
    for(int raw=1;raw<=2;raw++){
        assert(!poll() && !poll() && !poll());
        winios_look_signal(pid,0x6014c,raw,0,0,0);
        e=poll();assert(e);
        winios_look_signal(pid,0x6014c,0,0,0,0);assert(!poll());
    }
    winios_look_choice(1);e=poll();assert(e);
    now+=.51;assert(!winios_look_poll(1,1,1));
    uint64_t stale=winios_look_probe();
    winios_look_session(0);winios_look_session(1);
    winios_look_sample(stale,window,pid,123,1,1,1,640,360);
    winios_look_move(e,333,0,1);winios_drain_input();
    assert(!look.hwnd && total==3500);
    hidden=0;
    assert(!poll());
    for(mono=0;mono<=1;mono++){
        HWND c=(HWND)1;
        partial=1;winios_drv_set_cursor(window,c);
        assert(!poll() && !look.hidden);
        partial=0;winios_drv_set_cursor(window,c);
        assert(shown && ios_cursor_transparent(window,pid,c));
        assert(!ios_cursor_transparent(window,pid+1,c) && !ios_cursor_transparent((HWND)2,pid,c));
        int n=uploads;winios_drv_set_cursor(window,c);assert(uploads==n);
        assert(!poll() && look.hidden==LOOK_TRANSPARENT && !poll() && !poll());
        winios_look_signal(pid,0x6014c,1,0,0,0);
        assert(poll());
        winios_drv_destroy_cursor(c);
        assert(!poll() && !look.hidden && !lookEpoch);
        alpha=invert=1;winios_drv_set_cursor(window,c);
        assert(!poll() && !look.hidden && cursor_image.visible==1);
        winios_drv_destroy_cursor(c);alpha=0;winios_drv_set_cursor(window,c);
        assert(!poll() && !look.hidden && cursor_image.visible==1);
        winios_drv_set_cursor(window,NULL);assert(!shown && !ios_cursor_transparent(window,pid,c));
        alpha=invert=0;opaque=1;winios_drv_set_cursor(window,c);
        assert(!poll() && !look.hidden && cursor_image.visible==1);
        opaque=0;winios_drv_set_cursor(window,NULL);
    }
    for(int raw=0;raw<=2;raw++){
        if(raw) winios_look_signal(pid,0x6014c,raw,0,0,0);
        else {center();center();}
        assert(!poll());hidden=1;
        assert(!poll() && !poll() && poll());
        if(raw==2) {winios_look_clip(pid,0x6014c,1);assert(!lookEpoch);}
        for(int i=0;i<14;i++)poll();
        assert(!lookEpoch && !look.centered && !look.raw);
        hidden=0;assert(!poll());
    }
    for(int manual=0;manual<=1;manual++){
        pinned=hidden=1;
        assert(!poll() && !poll());
        if(manual)winios_look_choice(1);
        e=poll();assert(e);
        winios_look_move(e,99,0,1);
        winios_look_choice(manual?0:1);assert(!lookEpoch && poll()!=e);
        winios_drain_input();assert(total==3500);
        winios_look_choice(-1);assert(!poll() && look.suppress);
        focus=0;assert(!poll());focus=1;assert(!poll() && !poll() && !poll());
        hidden=0;assert(!poll());hidden=1;assert(!poll() && !poll() && !poll());
        winios_look_choice(0);assert(poll());
        assert(!winios_look_poll(0,1,1) && !lookEpoch);
        assert(poll());menu=1;assert(!poll());menu=0;
        pinned=hidden=0;assert(!poll());
    }
    // Transient mouse disconnect during loading/menu (-3) must not block future auto-capture.
    winios_look_choice(-3);assert(!poll() && !lookReleased && !look.suppress && winios_look_pinned()==0);
    hidden=pinned=1;assert(!poll() && !poll() && poll());
    assert(winios_look_pinned()==1);
    // Transient mouse disconnect (-3) drops current epoch & manual mode without sticky release.
    winios_look_choice(1);e=poll();assert(e && look.manual);
    winios_look_choice(-3);assert(!lookEpoch && !look.manual && !lookReleased && !look.suppress);
    assert(poll() && winios_look_pinned()==1);
    // Explicit release (-1) remains sticky across mouse disconnect (-3).
    winios_look_choice(-1);assert(!poll() && lookReleased);
    winios_look_choice(-3);assert(!poll() && lookReleased && look.suppress==LOOK_RELEASED);
    winios_look_choice(0);assert(poll());
    winios_look_clip(pid,0x6014c,1);assert(winios_look_pinned()==0);
    pinned=1;assert(poll() && winios_look_pinned()==1);
    winios_post_key(27,1);assert(!poll() && !lookEpoch);
    hidden=0;assert(!poll());winios_post_key(27,1);
    hidden=1;assert(!poll() && !poll() && poll());
    hidden=pinned=0;assert(!poll());winios_drain_input();
    // 215 MouseReader fusion into CS2Look: auxiliary signal activates capture
    // only while cursor is hidden/transparent and never overrides buy/Esc menus.
    winios_look_reader(1);
    assert(!poll() && !lookEpoch); // visible cursor (buy menu / Esc): never captures
    hidden=1;
    assert(!poll() && !poll()); // < 0.12s hide settle
    e=poll();assert(e && look.reader==1 && lookOverride==1);
    winios_look_move(e,12,0,1);winios_drain_input();assert(total==3512);
    winios_post_key(27,1);assert(!poll() && !lookEpoch && lookOverride==-1); // Esc releases even with reader=1
    hidden=0;assert(!poll());
    hidden=1;assert(!poll() && !poll() && poll()); // resumes cleanly once menu closes
    winios_look_reader(0);assert(!lookEpoch && !poll()); // clearing reader revokes immediately
    hidden=0;assert(!poll());winios_drain_input();
    puts("PASS transparent/visible/partial images, destroy, raw and center before hide, expiry, release, mode changes and MouseReader fusion");
    diagSession=1;diagFlags=1;for(int i=0;i<30;i++)poll();
    puts("PASS Wine foreground, ownership, clip, warp, raw, menu, Esc, focus, expiry, stale session, ring and flags");
}
'''

pure = section(swift,'// MARK: - Pure input mapping','// MARK: - Device glue')
moved = section(swift,'    private func moved(_ dx: Double','    private func firstGCDelta()').replace('private func moved','func moved')
uikit = section(swift,'    func uikitMoved(', '    /// The complete set of buttons UIKit')
s = 'import Foundation\n'+ pure + r'''
func CACurrentMediaTime()->Double { 1 }
class InputSettings { static let shared=InputSettings();var sensMouse=0.5 }
var packets=[(UInt32,Int32,Int32)]()
var expectedSource:Int32=1
func winios_look_move(_ e:UInt32,_ x:Int32,_ y:Int32,_ source:Int32){assert(source==expectedSource);if x != 0 || y != 0 {packets.append((e,x,y))}}
class Mouse {
    static let enabled=true
    var gcDeltaSeen=false, gcLive=false
    var lookEpoch:UInt32 {motionEpoch}
    var currentRoute:PointerRoute {route}
    func noteUIKitPointer(){}
    let motionLock=NSLock()
    var motionEpoch:UInt32=0
    var route=PointerRoute.absolute
    var gcDeltaLive=true,mouseInUseMirror=true
    var lastGCDeltaAt=0.0,carry=MotionCarry()
    var attachedMice=[1]
    func logRaw(_ s:String,_ x:Double,_ y:Double){}
    func noteDelivery(_ t:Double){}
    func postMotion(_ x:Double,_ y:Double){fatalError("duplicate motion")}
    func firstGCDelta(){}
    func setMouseInUse(_ x:Bool){}
''' + moved + uikit + r'''
}
let mouse=Mouse()
assert(!PointerPolicy.cs2Lock(epoch:7,focused:true,gcMotion:false,available:true))
assert(!PointerPolicy.cs2Lock(epoch:0,focused:true,gcMotion:true,available:true))
assert(!PointerPolicy.cs2Lock(epoch:7,focused:false,gcMotion:true,available:true))
assert(PointerPolicy.cs2Lock(epoch:7,focused:true,gcMotion:true,available:true))
assert(PointerPolicy.route(focused:true,hover:true,locked:false,cursorShown:false,absoluteAllowed:true) == .relative)
// 215 MouseReader policy: raw-capture (0x1) always reads motion; plain raw (0x4)
// and ll-hook (0x2) require explicit MADEIRA_POINTER_RAW_LOOK=1 so menus do not misfire.
assert(MouseReader.readsMotion(flags: MouseReader.rawCapture, enabled: true, rawLook: false))
assert(!MouseReader.readsMotion(flags: MouseReader.raw, enabled: true, rawLook: false))
assert(!MouseReader.readsMotion(flags: MouseReader.llHook, enabled: true, rawLook: false))
assert(MouseReader.readsMotion(flags: MouseReader.raw, enabled: true, rawLook: true))
assert(MouseReader.readsMotion(flags: MouseReader.llHook, enabled: true, rawLook: true))
assert(!MouseReader.readsMotion(flags: MouseReader.rawCapture | MouseReader.raw | MouseReader.llHook, enabled: false, rawLook: true))
assert(MouseReader.describe(0) == "cursor")
assert(MouseReader.describe(MouseReader.rawCapture | MouseReader.llHook | MouseReader.raw) == "raw-capture+ll-hook+raw")
assert(!PointerPolicy.cursorShown(desktop: true, directEnabled: true, reports: 1, shown: true, readsMotion: true))
assert(PointerPolicy.cursorShown(desktop: false, directEnabled: true, reports: 1, shown: false, hiddenAbsolute: true, readsMotion: true))
// When lookEpoch != 0, moved/uikitMoved MUST send only via winios_look_move (postMotion calls fatalError).
mouse.moved(300,1);assert(packets.isEmpty)
mouse.motionEpoch=7;mouse.route = .relative
for _ in 0..<3000 { mouse.moved(1,2) }
assert(packets.count==3000 && packets.allSatisfy{$0.0==7 && $0.2 == -1})
assert(packets.reduce(0){$0+Int($1.1)}==1500)
mouse.uikitMoved(20,20,src:"pan");assert(packets.count==3000)
mouse.gcDeltaSeen=true
mouse.uikitMoved(20,20,src:"hover");assert(packets.count==3000)
mouse.gcDeltaSeen=false;mouse.gcDeltaLive=false;expectedSource=2
for _ in 0..<100 { mouse.uikitMoved(40,-20,src:"pan") }
assert(packets.count==3100 && packets.suffix(100).allSatisfy{$0.0==7 && $0.1==20 && $0.2 == -10})
mouse.gcLive=true
mouse.uikitMoved(40,-20,src:"pan");assert(packets.count==3101)
mouse.motionEpoch=0;mouse.route = .absolute
mouse.uikitMoved(40,-20,src:"pan");assert(packets.count==3101)
print("PASS UIKit-only pan, button-only GC, GC ownership and lock eligibility")
var swipe=CS2Swipe<Int>()
for i in 0..<6 {
    swipe.begin(i,at:CGPoint(x:5,y:0))
    assert(swipe.move(99,to:CGPoint(x:1279,y:0),gain:1).dx==0)
    let d=swipe.move(i,to:CGPoint(x:605,y:0),gain:0.501)
    assert(d.dx==300 && d.dy==0)
    swipe.end(i)
    assert(swipe.move(i,to:CGPoint(x:0,y:0),gain:1).dx==0)
}
print("PASS 143 lift and repeated 1800 counts, 141 GCMouse 1500 counts with inverted y, 140 keyboard and hover no automatic lock")
'''
if __name__ == '__main__':
    cc = [os.environ['CC']] if os.environ.get('CC') else (['xcrun', 'clang'] if shutil.which('xcrun') else ['clang'])
    sc = [os.environ['SWIFTC']] if os.environ.get('SWIFTC') else (['xcrun', 'swiftc'] if shutil.which('xcrun') else ['swiftc'])
    with tempfile.TemporaryDirectory() as td:
        p=Path(td)
        (p/'look.c').write_text(c)
        subprocess.run([*cc,'-std=c11','-fsanitize=address,undefined','-I',app/'Winios',p/'look.c','-o',p/'look'],check=True)
        res=subprocess.run([p/'look'],capture_output=True,text=True)
        print(res.stderr, res.stdout)
        assert res.returncode==0 and res.stderr.count('[cs2-diag] input')==2
        (p/'main.swift').write_text(s)
        subprocess.run([*sc,p/'main.swift','-o',p/'motion'],check=True)
        subprocess.run([p/'motion'],check=True)
