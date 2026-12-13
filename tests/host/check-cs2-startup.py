#!/usr/bin/env python3
"""Exercise the real owner-thread Wine repair against a simulated virtual desktop."""
from pathlib import Path
import subprocess, tempfile

root = Path(__file__).resolve().parents[2]
driver = (root / 'build/win32u-unix/driver_ios.c').read_text()
repair = driver[driver.index('unsigned winios_drv_game_owner('):driver.index('/* Opt-in for engines which draw')]
stub = r'''
#include <assert.h>
#include <stdio.h>
#include "CS2Startup.h"
typedef unsigned DWORD;
typedef uintptr_t HWND;
typedef int BOOL;
typedef struct {int left,top,right,bottom;} RECT;
struct window_rects { RECT window, client; };
typedef struct { unsigned cbSize; HWND hwndFocus; } GUITHREADINFO;
enum {FALSE,TRUE, GWL_STYLE,GWL_EXSTYLE,GA_PARENT,GA_ROOT,GW_OWNER,MDT_DEFAULT,SWP_NOACTIVATE,SW_RESTORE};
enum {WS_CHILD=1,WS_DISABLED=2,WS_EX_TOOLWINDOW=4,WS_EX_NOACTIVATE=8,WS_MINIMIZE=16,HWND_TOP=0};
static unsigned tid=0x2d4, pid=0x2d0, style, exstyle, owner, shown=1;
static int restores, focuses, resizes, stale, badPlacement;
static HWND fg;
static RECT rect, screen={0,0,1280,720};
static unsigned get_window_thread(HWND h, DWORD *p){*p=pid; return tid;}
static HWND NtUserGetAncestor(HWND h,int type){return type==GA_ROOT?h:1;}
static HWND get_desktop_window(void){return 1;}
static HWND NtUserGetWindowRelative(HWND h,int type){return owner;}
static unsigned get_window_long(HWND h,int key){return key==GWL_STYLE?style:exstyle;}
static unsigned GetCurrentProcessId(void){return 0x2d0;}
static unsigned GetCurrentThreadId(void){return 0x2d4;}
static RECT get_virtual_screen_rect(int dpi,int mode){return screen;}
static int get_thread_dpi(void){return 96;}
static int is_window_visible(HWND h){return shown;}
static int get_window_rects(HWND h,int mode,struct window_rects *r,int dpi){r->window=r->client=rect;return 1;}
#define COORDS_SCREEN 0
static int intersect_rect(RECT *out,RECT *a,RECT *b){*out=*b;return b->right>0 && b->bottom>0;}
int winios_cs2_current(unsigned long long ticket){return ticket==1 && !stale;}
static void NtUserShowWindow(HWND h,int cmd){
    assert(cmd==9); restores++; style=0;
    if (!badPlacement) rect=screen;
    if (badPlacement==2) stale=1;
}
static int NtUserSetWindowPos(HWND h,int z,int x,int y,int w,int t,int flags){
    assert(x==0 && y==0 && w==1280 && t==720); resizes++;rect=screen;return 1;
}
static HWND NtUserGetForegroundWindow(void){return fg;}
static void set_foreground_window(HWND h,int a,int b){fg=h;}
static void winios_click_focus(HWND h,const char *why){assert(fg==h);focuses++;}
static void NtUserGetGUIThreadInfo(unsigned t,GUITHREADINFO *i){i->hwndFocus=fg;}
'''
test = r'''
int main(void) {
    assert(cs2_image("d:\\steamapps\\common\\cs\\game\\bin\\win64\\cs2.exe"));
    assert(!cs2_image("c:\\steam.exe") && !cs2_image("c:\\steamwebhelper.exe"));
    assert(!cs2_image("c:\\temp\\cs2.exe") && !cs2_image("d:\\game\\bin\\win64\\cs2.exe.bak"));
    for (int log=134;log<=136;log++){
        HWND h=log==134?0x200cc:0x200d4;
        struct cs2_startup s={.hwnd=h,.pid=pid,.tid=tid,.ticket=1,.usable=1};
        assert(!cs2_poll(&s,22,0,0,1,0));
        s.usable=0;s.parked=1;style=WS_MINIMIZE;rect=(RECT){-32000,-32000,-31840,-31968};
        assert(!cs2_poll(&s,23,0,0,0,0) && !s.pending);
        assert(cs2_poll(&s,25,1,0,0,0)==1 && !s.pending);
        assert(cs2_poll(&s,26,1,1,0,0)==1 && s.pending);
        assert(!cs2_claim(&s,26,tid+1));
        assert(cs2_claim(&s,26,tid) && !cs2_claim(&s,26,tid));
        fg=log==136?h:0;
        assert(winios_drv_restore_game(h,pid,1)==1);
        assert(fg==h && restores==log-133 && !resizes && focuses==restores);
        assert(!winios_drv_restore_game(h,pid,1));
        s.busy=0;s.usable=1;s.parked=0;
        assert(cs2_poll(&s,27,1,0,1,0)==1);
        assert(cs2_poll(&s,28,1,1,0,0)==1);
        assert(cs2_poll(&s,log==134?91:39,1,1,1,0)==2);
        s.parked=1;s.usable=0;
        assert(cs2_poll(&s,95,1,1,0,0)==1 && !s.pending);
        printf("PASS %d one restore and focus, valid placement retained, user minimize respected\n",log);
    }
    struct cs2_startup s={.hwnd=7,.pid=pid,.tid=tid,.parked=1};
    cs2_poll(&s,121,1,0,0,0);
    cs2_poll(&s,123,1,0,0,0);
    assert(!s.pending);
    cs2_poll(&s,124,1,0,0,1);
    assert(cs2_claim(&s,125,tid));
    style=WS_MINIMIZE;badPlacement=1;rect=(RECT){-32000,-32000,-31840,-31968};
    assert(winios_drv_restore_game(7,pid,1)==1 && resizes==1);
    s.busy=0;
    cs2_poll(&s,130,1,0,0,1);
    assert(!s.pending);
    s=(struct cs2_startup){.hwnd=7,.pid=pid,.tid=tid,.parked=1};
    cs2_poll(&s,30,1,0,0,0);cs2_poll(&s,31,1,0,0,0);
    assert(!cs2_claim(&s,36,tid));
    assert(winios_drv_restore_game(7,pid+1,1)<0);
    tid++; assert(winios_drv_restore_game(7,pid,1)<0); tid--;
    owner=1; assert(winios_drv_restore_game(7,pid,1)<0); owner=0;
    exstyle=WS_EX_TOOLWINDOW; assert(winios_drv_restore_game(7,pid,1)<0);exstyle=0;
    style=WS_CHILD;assert(winios_drv_restore_game(7,pid,1)<0);
    style=WS_MINIMIZE;badPlacement=2;
    assert(winios_drv_restore_game(7,pid,2)<0 && !stale);
    assert(winios_drv_restore_game(7,pid,1)<0 && stale && focuses==4 && resizes==1);
    puts("PASS manual, Wine screen fallback, expired request, stale callback, other owner and dialog");
}
'''
with tempfile.TemporaryDirectory() as tmp:
    exe = Path(tmp) / 'test'
    subprocess.run(['xcrun', 'clang', '-fsanitize=address,undefined', '-I', root / 'app/Madeira/Winios',
                    '-x','c','-', '-o',exe],input=stub+repair+test,text=True,check=True)
    subprocess.run([exe],check=True)
