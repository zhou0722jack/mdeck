#!/usr/bin/env python3
"""Drive both Wine paths in one process. Stub IPC, focus, DPI and hooks, not
the server queue, WM_INPUT conversion, raw data copy or captured mouse message."""
from pathlib import Path
import os, runpy, shutil, subprocess, tempfile

root = Path(__file__).resolve().parents[2]
def find_wine_root():
    if os.environ.get('WINE_SRC'):
        return Path(os.environ['WINE_SRC'])
    if (root / 'wine/dlls/win32u/rawinput.c').exists():
        return root / 'wine'
    common = subprocess.check_output(['git', '-C', str(root), 'rev-parse', '--git-common-dir'], text=True).strip()
    common_path = Path(common) if Path(common).is_absolute() else (root / common).resolve()
    cand = common_path.parent / 'wine'
    if (cand / 'dlls/win32u/rawinput.c').exists():
        return cand
    return root / 'wine'

wine_root = find_wine_root()
native = root / 'app/Madeira/Winios'
unix = root / 'build/win32u-unix'
q = (root/'build/wineserver/queue_ios.c').read_text()
m = (unix/'message_ios.c').read_text()
d = (unix/'driver_ios.c').read_text()
w = (native/'Winios.m').read_text()
raw = (wine_root/'dlls/win32u/rawinput.c').read_text()
swift = runpy.run_path(str(Path(__file__).with_name('check-cs2-look.py')))['s'].split('let mouse=Mouse()')[0]
swift += r'''
let mouse=Mouse()
mouse.motionEpoch=7
mouse.route = .relative
var swipe=CS2Swipe<Int>()
for i in 0..<48 {
    let direction: Double = i < 16 ? 1 : -1
    let start = CGPoint(x:640,y:360)
    let end = CGPoint(x:640+600*direction,y:360-300*direction)
    swipe.begin(i,at:start)
    let d=swipe.move(i,to:end,gain:0.501)
    swipe.end(i)
    assert(swipe.move(i,to:start,gain:1).dx==0)
    mouse.moved(Double(600*direction),Double(300*direction))
    assert(packets.count==i+1)
    print(d.dx,d.dy,packets[i].1,packets[i].2)
}
'''

def cut(src, start, end):
    i = src.index(start)
    return src[i:src.index(end, i)]

def fn(src, name):
    return cut(src, name, '\n}') + '\n}\n'

c = r'''
#include <assert.h>
#include <limits.h>
#include <stdbool.h>
#include <stdio.h>
#include <pthread.h>
#include <stdatomic.h>
#include "ntstatus.h"
#include "wine/server_protocol.h"
#include "wine/list.h"
#include "hidusage.h"
#include "CS2Startup.h"
#include "CS2Look.h"
#define GAME 0x6014c
#define TARGET 0x60150
#define PID 720
#define QS_HARDWARE 0x40000000
#define WM_NCMOUSEFIRST WM_NCMOUSEMOVE
#define SHARED_WRITE_BEGIN(p,t) { t *shared=(p);
#define SHARED_WRITE_END }
#define mem_alloc malloc
#define release_object(x) ((void)0)
#define update_desktop_key_state(...) ((void)0)
#define update_thread_input_key_state(...) ((void)0)
#define queue_hotkey_message(...) 0
#define set_queue_bits(...) ((void)0)
#define clear_queue_bits(...) ((void)0)
#define prepend_cursor_history(...) ((void)0)
#define get_tick_count() 100
#define is_window_visible(w) (!!(w))
#define is_window_transparent(w) 0
#define is_child_window(p,c) 0
#define update_desktop_cursor_window(...) 0
#define shallow_window_from_point(...) GAME
#define window_thread_from_point(h,x,y) get_window_thread(h)
#define get_user_full_handle(w) (w)
#define send_hook_ll_message(...) 0
#define get_reply_max_size() 8192
#define set_error(x) assert(0)
#define is_machine_64bit(x) 1
#define DECL_HANDLER(n) void n(struct n##_request *req,struct n##_reply *reply)
static void *mem_append(void *p,const void *s,int n){if(n) memcpy(p,s,n);return (char*)p+n;}
static union {struct hardware_msg_data h; unsigned char b[8192];} out;
static void set_reply_data(void *p,int n){memcpy(out.b,p,n);}
static void set_reply_data_ptr(void *p,int n){set_reply_data(p,n);free(p);}
static unsigned last_input_time,monotonic_time;
static _Atomic uint64_t diagSession=1;
static atomic_int diagFlags=1, crashFocus, crashCapture;
static unsigned cs2_target_pid(void){return 0;}
static double now=10;
static double winios_now_mono(void){return now;}
static double CACurrentMediaTime(void){return 10;}
struct process { unsigned id; struct rawinput_device *rawinput_mouse,*rawinput_kbd; struct list rawinput_entry;
    struct rawinput_device *rawinput_devices;unsigned rawinput_device_count; };
struct desktop {desktop_shm_t *shared; struct thread_input *foreground_input; unsigned clip_flags; struct list threads;};
struct thread_input {input_shm_t *shared; struct list msg_list; struct desktop *desktop; unsigned user_time;};
struct msg_queue {struct thread_input *input;int cursor_count;};
struct thread {struct process *process;struct msg_queue *queue;struct list desktop_entry;};
static input_shm_t gui={.focus=GAME,.active=GAME};
static desktop_shm_t screen={.cursor.clip={0,0,1280,720}};
static struct desktop desk={&screen};
static struct thread_input mainInput={&gui,LIST_INIT(mainInput.msg_list),&desk};
static struct thread_input rawInput={&gui,LIST_INIT(rawInput.msg_list),&desk};
static struct msg_queue mainQ={&mainInput},rawQ={&rawInput};
static struct process game={PID}, steam={900};
static struct thread ui={&game,&mainQ},reader={&game,&rawQ},*current=&ui;
static struct list rawinput_processes=LIST_INIT(rawinput_processes);
static struct thread *get_window_thread(unsigned h){return h==GAME?&ui:h==TARGET?&reader:NULL;}
static user_handle_t ios_tap_route_fallback(struct desktop *d, user_handle_t hit, user_handle_t addr, int x, int y) {
    (void)d; (void)addr; (void)x; (void)y; return hit;
}
#define set_window_rect_visible(w, r) ((void)0)
#define update_pointer_from_msg(t, m) ((void)0)
static int winios_drv_look_front(unsigned h,unsigned p){return h==gui.active && p==PID;}
static void lookCursor(int mode){}
''' + cut(w,'static pthread_mutex_t lookLock','static _Atomic(uintptr_t) g_restore_foreground') + '''
''' + cut(q,'struct message\n{','struct timer\n{') + r'''
static void free_message(struct message *m){free(m->data);free(m);}
''' + ''.join(fn(q, sig) for sig in [
    'static struct message *alloc_hardware_message(', 'static int update_desktop_cursor_pos(',
    'static inline int check_msg_filter(', 'static inline int get_hardware_msg_bit(',
    'static inline unsigned int get_unique_id(', 'static struct message *find_mouse_message(',
    'static int merge_mousewheel(', 'static int merge_mousemove(', 'static int merge_unique_message(',
    'static int merge_message(', 'static void release_hardware_message(',
    'static user_handle_t find_hardware_message_window(', 'static unsigned int get_rawinput_device_flags(',
    'static struct rawinput_device *find_rawinput_device(', 'static const struct rawinput_device *look_mouse_device(',
    'static int look_foreground(', 'static void queue_hardware_message( struct desktop *desktop, struct message *msg, int always_queue )\n{',
    'static struct thread *get_foreground_thread(']) + r'''
#define WINE_MOUSE_HANDLE 1
#define get_first_global_hook(...) NULL
static void (*winios_direct_cursor_reader)(unsigned);
static const void *request_data;
static size_t request_bytes;
#define get_req_data() request_data
#define get_req_data_size() request_bytes
#define wine_server_add_data(r,p,n) (request_data=(p),request_bytes=(n))
''' + fn(q,'static bool rawmouse_init(') + cut(q,'struct rawinput_message\n{','/* Madeira mouse-reader:') + \
    cut(q,'static void look_report_reader(', '/* Capture is confined') + \
    cut(q,'static void queue_look_motion(', 'static int queue_keyboard_message(') + \
    cut(q,'static int check_hw_message_filter(', '/* increment (or decrement') + \
    fn(q,'DECL_HANDLER(get_rawinput_buffer)') + r'''
static int server_send_hardware_message(HWND hwnd,UINT flags,const INPUT *input,LPARAM lparam){
    struct send_hardware_message_request request={0},*req=&request;
    struct desktop *desktop=&desk;
    unsigned origin=IMO_HARDWARE;
    struct msg_queue *sender=NULL;
    bool rawinput=!!(flags & SEND_HWMSG_RAWINPUT);
    int wait=0;
    request_data=NULL; request_bytes=0;
    assert(!hwnd && input->type==INPUT_MOUSE);
    req->flags=flags;
    req->input.type=input->type;
    switch(input->type){
''' + cut(m[m.index('NTSTATUS server_send_hardware_message('):],'        case INPUT_MOUSE:', '        case INPUT_KEYBOARD:') + '''
    }
    switch(req->input.type){
''' + cut(q[q.index('DECL_HANDLER(send_hardware_message)'):],'    case INPUT_MOUSE:', '    case INPUT_KEYBOARD:') + r'''
    }
    return wait;
}
''' + fn(d,'int winios_drv_post_look(') + r'''
static void winios_drv_post_mouse(int x,int y,unsigned flags,unsigned data,void *h){assert(0);}
static void winios_drv_post_key(unsigned short k,unsigned f){}
static void winios_drv_post_text(unsigned s,unsigned short k,int shift){}
''' + cut(w,'#define WINIOS_RING_SIZE','static void winios_game_cursor_touch(int x, int y);') + \
    fn(w,'void winios_look_move(') + fn(w,'static BOOL winios_drain_input(') + r'''
struct user_thread_info {struct hardware_msg_data *rawinput;};
static struct user_thread_info local;
#define get_user_thread_info() (&local)
#define TRACE(...)
#define WARN(...)
#define FIXME(...)
#define RtlSetLastWin32Error(x) ((void)0)
#define point_phys_to_win_dpi(h,p) (p)
#define wine_server_user_handle(h) ((unsigned)(uintptr_t)(h))
static HWND foreground(void){return (HWND)(uintptr_t)gui.active;}
#define NtUserGetForegroundWindow() foreground()
#undef GetCurrentProcessId
#define GetCurrentProcessId() (current->process->id)
#define is_current_thread_window(h) (current==get_window_thread(wine_server_user_handle(h)))
#define check_hwnd_filter(m,h) (!(h)||(m)->hwnd==(h))
#define set_thread_dpi_awareness_context(x) ((void)0)
#define screen_to_client(h,p) ((void)0)
#define accept_hardware_message(id) release_hardware_message(current->queue,id)
static int query(GUITHREADINFO *p){p->hwndActive=foreground();p->hwndFocus=(HWND)(uintptr_t)gui.focus;p->flags=gui.menu_owner;p->hwndCapture=0;return 1;}
#define NtUserGetGUIThreadInfo(t,p) query(p)
#define NtUserGetAncestor(h,t) (h)
#define map_rect_virt_to_raw(r,dpi) (r)
#define map_rect_raw_to_virt(r,dpi) (r)
struct object_lock { int read; };
#define OBJECT_LOCK_INIT {0}
#define get_shared_desktop(l,p) (*(p)=&screen,(l)->read++?0:STATUS_PENDING)
#define NtGetTickCount() screen.cursor.last_change
#define SetRect(r,a,b,c,d) (*(r)=(RECT){a,b,c,d})
static struct {BOOL (*pGetCursorPos)(POINT *);} *user_driver;
#define window_from_point(h,p,ht,f) (*(ht)=HTCLIENT,(h))
#define get_window_relative(...) NULL
#define update_current_mouse_window(...)
#define is_mouse_in_pointer_enabled(h) 0
#define pointer_buttons_from_mouse_buttons(w) 0
#define send_message(...) 0
#define call_hooks(...) 0
#define get_class_long(...) 0
#define get_system_metrics(...) 0
#define NtUserGetDoubleClickTime() 0
#define send_parent_notify(...)
#define get_window_long(...) 0
#define set_foreground_window(...) 0
''' + fn((wine_root/'dlls/win32u/input.c').read_text(),'BOOL WINAPI NtUserGetCursorPos(').replace('NtUserGetCursorPos','desktop_GetCursorPos') + \
    fn((unix/'input_ios.c').read_text(),'BOOL WINAPI NtUserGetCursorPos(') + \
    fn(m,'static BOOL process_mouse_message(') + \
    fn(raw,'UINT WINAPI NtUserGetRawInputData(').replace('NtUserGetRawInputData','wine_GetRawInputData') + \
    fn((unix/'rawinput_ios.c').read_text(),'UINT WINAPI NtUserGetRawInputData(') + \
    cut(raw,'BOOL process_rawinput_message(', '    if (msg->message == WM_INPUT_DEVICE_CHANGE)') + \
    cut(raw,'        struct hardware_msg_data *tmp;', '    }\n\n    msg->pt') + \
    cut(raw,'    msg->pt = point_phys_to_win_dpi(', 'static void post_device_notifications(') + \
    fn(m,'static BOOL process_look_message(') + r'''
/* Use the actual Wine registration and server handlers, including removal
 * from a separate SDL reader thread. Only the IPC transport is local. */
#define get_visible_winstation() ((struct winstation*)1)
#define get_input_desktop(w) (&desk)
#define get_hardware_input_desktop(w) (&desk)
#define get_current_queue() current->queue
#define get_user_object(...) 1
#define set_win32_error(x) assert(0)
#define set_cursor_pos(d,x,y) ((void)0)
#define update_desktop_cursor_handle(...) ((void)0)
#define set_clip_rectangle(d,r,f,s) ((d)->clip_flags=(f))
''' + fn(q,'void set_rawinput_process(') + fn(q,'DECL_HANDLER(update_rawinput_devices)') + \
    fn(q,'DECL_HANDLER(set_cursor)') + r'''
static RAWINPUTDEVICE *registered_devices;
static UINT registered_device_count;
static pthread_mutex_t rawinput_mutex=PTHREAD_MUTEX_INITIALIZER;
#define post_device_notifications(...) ((void)0)
#define rawinput_update_device_list(...) ((void)0)
#define SERVER_START_REQ(name) {struct name##_request req_storage={0},*req=&req_storage;
#define SERVER_END_REQ }
#define wine_server_call_err(req) (update_rawinput_devices(req,NULL),0)
''' + fn(raw,'static void register_rawinput_device(') + \
    fn(raw,'BOOL WINAPI NtUserRegisterRawInputDevices(').replace('NtUserRegisterRawInputDevices','wine_RegisterRawInputDevices') + \
    fn((unix/'rawinput_ios.c').read_text(),'BOOL WINAPI NtUserRegisterRawInputDevices(') + r'''
static void cursor_request(unsigned flags,int x,int y){
    struct set_cursor_request req={.flags=flags,.handle=GAME,.x=x,.y=y};
    struct set_cursor_reply reply={0};
    set_cursor(&req,&reply);
}
static struct rawinput_device device;
static int automatic;
static unsigned start(int mode,int x){
    winios_look_session(1);
    winios_look_sample(winios_look_probe(),(HWND)GAME,PID,123,1,automatic,automatic,640,360);
    if(!automatic) winios_look_choice(1);
    now+=.13;
    screen.cursor.x=x;screen.cursor.y=360;
    device=(struct rawinput_device){.target=mode==2?TARGET:0,.flags=mode>=2?RIDEV_NOLEGACY:0};
    device.usage=MAKELONG(HID_USAGE_GENERIC_MOUSE,HID_USAGE_PAGE_GENERIC);
    game.rawinput_devices=&device;game.rawinput_device_count=!!mode;
    game.rawinput_mouse=mode?find_rawinput_device(&game,MAKELONG(2,1)):NULL;
    return winios_look_poll(1,1,1);
}
static int readmsg(MSG *msg){
    struct get_message_reply r={0};
    if(!get_hardware_message(current,0,0,0,~0u,PM_REMOVE,&r)) return 0;
    *msg=(MSG){.message=r.msg,.hwnd=(HWND)(uintptr_t)r.win,.pt={r.x,r.y},.lParam=r.lparam};
    if(out.h.flags & CS2_LOOK_PACKET)
        assert(process_look_message(msg,out.h.hw_id,&out.h,NULL,0,~0u,1));
    else if(r.msg==WM_INPUT) assert(process_rawinput_message(msg,out.h.hw_id,&out.h));
    else assert(process_mouse_message(msg,out.h.hw_id,0,NULL,0,~0u,1));
    return 1;
}
static int samples[48][2][2];
static void run(int old,int mode,int x,int sign,int source){
    unsigned e=start(mode,x);
    assert(e);
    if(old) winios_look_choice(-1); /* 151 has no virtual position override */
    int sum=0,rawX=0,rawY=0,n=0,move=x;
    POINT p;
    for(int i=0;i<48;i++){
        int dx=sign*samples[i][source][0],dy=sign*samples[i][source][1];
        if(old) assert(winios_drv_post_look(0,dx,dy));
        else {winios_look_move(e,dx,dy,source);assert(winios_drain_input());}
        sum+=sign*(i<16?300:-300);
        assert(NtUserGetCursorPos(&p));
        if(!old) assert(p.x==x+sum && p.y==360-sum/2 && screen.cursor.x==x);
        if(i%4!=3) continue; /* multiple moves before polling */
        MSG msg;
        if(mode==3){
            struct get_rawinput_buffer_request req={.header_size=sizeof(RAWINPUTHEADER),.read_data=1};
            struct get_rawinput_buffer_reply reply={0};
            get_rawinput_buffer(&req,&reply);
            assert(reply.count==4);
            for(int j=0;j<4;j++){
                RAWINPUT *data=((RAWINPUT*)out.b)+j;
                assert(!data->data.mouse.usFlags);
                rawX+=data->data.mouse.lLastX;rawY+=data->data.mouse.lLastY;n++;
            }
        }
        for(int t=0;t<2;t++){
            current=t?&reader:&ui;
            while(readmsg(&msg)){
                if(msg.message==WM_MOUSEMOVE){
                    assert(mode<2 && !t && msg.hwnd==(HWND)GAME);
                    move=(short)LOWORD(msg.lParam);
                    if(!old) assert(move==x+sum && (short)HIWORD(msg.lParam)==360-sum/2);
                } else {
                    assert(msg.message==WM_INPUT && mode && t==(mode==2));
                    RAWINPUT data;UINT bytes=0;
                    HRAWINPUT h=(HRAWINPUT)msg.lParam;
                    assert(!NtUserGetRawInputData(h,RID_INPUT,NULL,&bytes,sizeof(RAWINPUTHEADER)));
                    assert(NtUserGetRawInputData(h,RID_INPUT,&data,&bytes,sizeof(RAWINPUTHEADER))==sizeof(data));
                    assert(!data.data.mouse.usFlags && !data.data.mouse.usButtonFlags && !data.data.mouse.ulExtraInformation);
                    rawX+=data.data.mouse.lLastX;rawY+=data.data.mouse.lLastY;n++;
                }
            }
        }
        current=&ui;
        if(mode) assert(rawX==sum && rawY==-sum/2 && n==i+1);
        if(!old && mode<2) assert(move==x+sum);
        if(old && i==15){
            assert(move==p.x && move==(sign>0?1279:0));
            printf("151 start=%d requested=%d WM_MOUSEMOVE/GetCursorPos=%d raw=%d\n",x,sum,move-x,rawX);
        }
    }
    if(!old && mode) assert(lookCounts[LOOK_RAW_DATA]+lookCounts[LOOK_RAW_BUFFER]==48);
    if(!old && mode<2) assert(lookCounts[LOOK_MOVE_MSG]==12 && lookCounts[LOOK_MOVE_QUEUE]==12);
    if(!old) {
        assert(lookCounts[LOOK_SENT]==48 && lookCounts[LOOK_SERVER]==48 && !lookCounts[LOOK_DROP]);
        assert(lookCounts[source?LOOK_MOUSE:LOOK_TOUCH]==48);
        assert(lookCounts[LOOK_REGISTERED]==(mode?48:0));
        assert(lookCounts[LOOK_RAW_QUEUE]==(mode?48:0));
        assert(lookCounts[LOOK_TARGET]==(mode==2?48:0));
        assert(lookCounts[LOOK_EXCLUSIVE]==(mode>=2?48:0));
    }
    winios_look_choice(-1);
    assert(NtUserGetCursorPos(&p) && p.x==screen.cursor.x);
}
static void sweep(int startX,int sign){
    unsigned e=start(1,startX);
    MSG msg;POINT p;
    int x=startX,y=360,rawX=0,rawY=0;
    for(int i=0;i<300;i++){
        int delta=(i<100?1:-1)*sign*800;
        x+=delta;y-=delta;
        winios_look_move(e,delta,-delta,2);
        assert(winios_drain_input());
        assert(NtUserGetCursorPos(&p) && p.x==x && p.y==y);
        assert(readmsg(&msg) && msg.message==WM_INPUT);
        RAWINPUT data; UINT bytes=sizeof(data);
        assert(NtUserGetRawInputData((HRAWINPUT)msg.lParam,RID_INPUT,&data,&bytes,sizeof(RAWINPUTHEADER))==sizeof(data));
        rawX+=data.data.mouse.lLastX;rawY+=data.data.mouse.lLastY;
        assert(rawX==x-startX && rawY==y-360);
        assert(readmsg(&msg) && msg.message==WM_MOUSEMOVE && msg.pt.x==x && msg.pt.y==y);
        assert((short)LOWORD(msg.lParam)==max(-32768,min(x,32767)));
        assert((short)HIWORD(msg.lParam)==max(-32768,min(y,32767)));
        assert(!readmsg(&msg));
    }
    assert(lookCounts[LOOK_PACK_LIMIT] && lookCounts[LOOK_UIKIT]==300 && !lookCounts[LOOK_DROP]);
    cursor_request(SET_CURSOR_POS,640,360);assert(lookCounts[LOOK_WARP]==1);
    assert(NtUserGetCursorPos(&p) && p.x==640 && p.y==360 && screen.cursor.x==startX);
    winios_look_move(e,5,-7,1);assert(winios_drain_input());
    assert(readmsg(&msg) && msg.message==WM_INPUT && readmsg(&msg) && msg.message==WM_MOUSEMOVE);
    assert(LOWORD(msg.lParam)==645 && HIWORD(msg.lParam)==353 && !readmsg(&msg));
}
static void registration(void){
    RAWINPUTDEVICE raw={1,2,RIDEV_INPUTSINK|RIDEV_NOLEGACY,NULL};
    winios_look_session(1);
    winios_look_sample(winios_look_probe(),(HWND)GAME,PID,123,1,0,0,640,360);
    current=&reader;
    assert(!NtUserRegisterRawInputDevices(&raw,1,sizeof(raw)) && !game.rawinput_mouse);
    raw.hwndTarget=(HWND)TARGET;
    assert(NtUserRegisterRawInputDevices(&raw,1,sizeof(raw)) && game.rawinput_mouse);
    assert(game.rawinput_mouse->usage==MAKELONG(2,1) && look.raw==1 && !winios_look_poll(1,1,1));
    now+=.06;current=&ui;
    assert(winios_look_sample(winios_look_probe(),(HWND)GAME,PID,123,1,LOOK_TRANSPARENT,0,640,360));
    cursor_request(CS2_LOOK_READER,0,0);
    now+=.13;unsigned e=winios_look_poll(1,1,1);assert(e);
    winios_look_move(e,2,0,1);assert(winios_drain_input());
    current=&reader;MSG msg;assert(readmsg(&msg) && msg.message==WM_INPUT && !readmsg(&msg));
    raw.dwFlags=RIDEV_REMOVE;raw.hwndTarget=NULL;
    assert(NtUserRegisterRawInputDevices(&raw,1,sizeof(raw)) && !game.rawinput_mouse && !lookEpoch);
    raw.dwFlags=0;
    assert(NtUserRegisterRawInputDevices(&raw,1,sizeof(raw)) && !look.raw);
    current=&ui;
    cursor_request(SET_CURSOR_CLIP|SET_CURSOR_FSCLIP,0,0);assert(!look.raw);
    cursor_request(SET_CURSOR_CLIP,0,0);assert(look.raw==2 && winios_look_poll(1,1,1));
    cursor_request(SET_CURSOR_NOCLIP,0,0);assert(!lookEpoch);
    cursor_request(SET_CURSOR_POS,640,360);cursor_request(SET_CURSOR_POS,640,360);
    assert(look.centered && winios_look_poll(1,1,1));
    assert(lookCounts[LOOK_CENTER]==2 && lookCounts[LOOK_CLIP]==1 && lookCounts[LOOK_UNCLIP]==1);
    assert(lookCounts[LOOK_REGISTER]==2 && lookCounts[LOOK_REMOVE]==1 && lookCounts[LOOK_REG_FAIL]==1);
    free(game.rawinput_devices);free(registered_devices);
    puts("PASS Wine registration through server, invalid INPUTSINK, reader thread, unregister, clip, unclip and recenter diagnostics");
}
int main(void){
    for(int i=0;i<48;i++) for(int j=0;j<2;j++)
        assert(scanf("%d%d",&samples[i][j][0],&samples[i][j][1])==2);
    desk.foreground_input=&mainInput;
    list_init(&desk.threads);list_add_tail(&desk.threads,&ui.desktop_entry);
    list_add_tail(&rawinput_processes,&game.rawinput_entry);
    registration();
    for(automatic=0;automatic<=1;automatic++){
    for(int i=0;i<3;i++)for(int s=-1;s<=1;s+=2){
        int x=(int[]){0,640,1279}[i];
        run(1,1,x,s,0);
        for(int source=0;source<2;source++)
            for(int mode=0;mode<4;mode++)run(0,mode,x,s,source);
        sweep(x,s);
    }
    MSG msg;POINT p;
    for(int reason=0;reason<6;reason++){
        unsigned e=start(1,1279);
        winios_look_move(e,30,0,0);assert(winios_drain_input());
        if(reason==0)gui.focus=0;
        if(reason==1)gui.menu_owner=GAME;
        if(reason==2)winios_look_choice(-1);
        if(reason==3)assert(start(1,1279)!=e);
        if(reason==4)winios_look_sample(winios_look_probe(),(HWND)TARGET,PID,124,1,1,1,640,360);
        if(reason==5)winios_look_choice(automatic?1:0);
        assert(!readmsg(&msg) && NtUserGetCursorPos(&p) && p.x==1279);
        gui.focus=GAME;gui.menu_owner=0;
    }
    unsigned e=start(2,0);
    reader.process=&steam;
    winios_look_move(e,400,0,1);assert(winios_drain_input());
    assert(list_empty(&rawInput.msg_list) && lookCounts[LOOK_DROP]==1);
    reader.process=&game;
    e=start(0,1279);
    int x=640,y=360;
    assert(winios_look_position(0,PID,GAME,&x,&y,0,0,1));
    assert(!readmsg(&msg));
    winios_look_move(e,51,0,1);assert(winios_drain_input());
    assert(readmsg(&msg) && LOWORD(msg.lParam)==691 && !readmsg(&msg));
    assert(NtUserGetCursorPos(&p) && p.x==691 && screen.cursor.x==1279);
    e=start(1,640);
    desk.clip_flags=SET_CURSOR_CLIP|SET_CURSOR_FSCLIP;look_report_reader(&desk,&game);assert(!look.raw);
    desk.clip_flags=SET_CURSOR_CLIP;look_report_reader(&desk,&game);assert(look.raw==2);
    desk.clip_flags=SET_CURSOR_NOCLIP;look_report_reader(&desk,&game);assert(!look.raw);
    device.flags=RIDEV_INPUTSINK|RIDEV_NOLEGACY;device.target=TARGET;
    look_report_reader(&desk,&game);assert(look.raw==1);
    reader.process=&steam;look_report_reader(&desk,&game);assert(!look.raw);reader.process=&game;
    device.target=0;look_report_reader(&desk,&game);assert(!look.raw);
    device.flags=RIDEV_EXCLUDE;
    assert(!look_mouse_device(&game));
    winios_look_move(e,3,0,1);assert(winios_drain_input());
    assert(readmsg(&msg) && msg.message==WM_MOUSEMOVE && !readmsg(&msg));
    game.rawinput_mouse=NULL;
    device.usage=MAKELONG(0,1);device.flags=RIDEV_PAGEONLY;
    winios_look_move(e,3,0,1);assert(winios_drain_input());
    assert(readmsg(&msg) && msg.message==WM_INPUT && readmsg(&msg) && msg.message==WM_MOUSEMOVE && !readmsg(&msg));
    game.rawinput_device_count=0;look_report_reader(&desk,&game);assert(!look.raw);
    e=start(2,640);winios_look_move(e,30,0,1);assert(winios_drain_input());
    game.rawinput_mouse=NULL;game.rawinput_device_count=0;
    current=&reader;assert(!readmsg(&msg) && lookCounts[LOOK_DROP]==1);current=&ui;
    printf("PASS %s +/-80000 reverse 160000, packed bounds, full MSG.pt/GetCursorPos/raw, warp, explicit clip, PAGEONLY, EXCLUDE, INPUTSINK, stale target and mode\n",automatic?"automatic":"manual");
    }
    // MouseReader auxiliary signal through CS2Look + full Wine delivery without double-delta
    {
        MSG msg;
        winios_look_session(1);
        winios_look_sample(winios_look_probe(),(HWND)GAME,PID,123,1,0,0,640,360);
        winios_look_reader(1);
        now+=.13;assert(!winios_look_poll(1,1,1)); // visible menu cursor: reader alone does not capture
        winios_look_sample(winios_look_probe(),(HWND)GAME,PID,123,1,LOOK_TRANSPARENT,0,640,360);
        now+=.13;unsigned re=winios_look_poll(1,1,1);assert(re);
        device=(struct rawinput_device){.target=0,.flags=0,.usage=MAKELONG(HID_USAGE_GENERIC_MOUSE,HID_USAGE_PAGE_GENERIC)};
        game.rawinput_devices=&device;game.rawinput_device_count=1;game.rawinput_mouse=&device;
        winios_look_move(re,42,-17,1);assert(winios_drain_input());
        assert(readmsg(&msg) && msg.message==WM_INPUT);
        RAWINPUT data;UINT bytes=sizeof(data);
        assert(NtUserGetRawInputData((HRAWINPUT)msg.lParam,RID_INPUT,&data,&bytes,sizeof(RAWINPUTHEADER))==sizeof(data));
        assert(data.data.mouse.lLastX==42 && data.data.mouse.lLastY==-17);
        assert(readmsg(&msg) && msg.message==WM_MOUSEMOVE && !readmsg(&msg));
        winios_look_reader(0);assert(!winios_look_poll(1,1,1));
        game.rawinput_mouse=NULL;game.rawinput_device_count=0;
    }
    free(local.rawinput);
    puts("PASS manual +/-4800 then reverse 9600: WM_MOUSEMOVE, GetCursorPos, explicit and focus raw targets, NOLEGACY, buffered, warp, stale queue, foreign target, MouseReader fusion");
}
'''

cc = [os.environ['CC']] if os.environ.get('CC') else (['xcrun', 'clang'] if shutil.which('xcrun') else ['clang'])
sc = [os.environ['SWIFTC']] if os.environ.get('SWIFTC') else (['xcrun', 'swiftc'] if shutil.which('xcrun') else ['swiftc'])
wine_build_inc = wine_root / 'build-macos/include'
inc_flags = ['-I', native, '-I', wine_root / 'include']
if wine_build_inc.exists():
    inc_flags += ['-I', wine_build_inc]
with tempfile.TemporaryDirectory() as td:
    exe = Path(td)/'wine-motion'
    subprocess.run([*cc,'-std=gnu11','-D__WINESRC__','-DWINE_UNIX_LIB','-fshort-wchar',
                    '-fsanitize=address,undefined','-fno-sanitize-recover=all',*inc_flags,
                    '-x','c','-','-o',exe],input=c,text=True,check=True)
    motion = Path(td)/'motion'
    subprocess.run([*sc,'-','-o',motion],input=swift,text=True,check=True)
    samples = subprocess.check_output([motion],text=True)
    result = subprocess.run([exe],input=samples,capture_output=True,text=True)
    if result.returncode: print(result.stderr[-1200:])
    result.check_returncode()
    print(result.stdout,end='')
