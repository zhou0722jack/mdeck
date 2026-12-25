/* Winios.h — registration entry point for the iOS user_driver.
 *
 * winios.drv is Madeira's iOS-side replacement for Wine's per-platform
 * display drivers (winemac.drv, winex11.drv, etc.). It plugs into the
 * win32u-unix `__wine_set_user_driver` extension point, providing the
 * minimum-viable pieces of the user_driver_funcs interface that real
 * games need: window lifecycle (CreateWindow → UIView/CAMetalLayer),
 * event pump (PeekMessage → drained UIKit events), display device
 * description, and touch→mouse input.
 *
 * Most slots in the driver struct are intentionally left NULL.
 * __wine_set_user_driver's SET_USER_FUNC fallback fills missing slots
 * with the always-success nulldrv_* stubs in win32u/driver.c, which is
 * fine for everything DXMT-rendered games need (they own the actual
 * graphics surface via CAMetalLayer; we just bridge windowing/input).
 *
 * Lifecycle: load_display_driver() in build/win32u-unix/driver_ios.c
 * calls winios_drv_register() at first user_driver lazy-load, replacing
 * the current null_user_driver registration on iOS.
 */
#ifndef WINIOS_DRV_H
#define WINIOS_DRV_H

#include "WiniosGamepad.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Build the driver-funcs struct and register it via __wine_set_user_driver.
 * Idempotent: safe to call repeatedly; first call wins. */
void winios_drv_register(void);

/* Touch → mouse bridge. Called by Madeira Swift's UIKit gesture
 * handlers; events are queued to a thread-safe ring buffer and drained
 * inside winios_pProcessEvents. (x, y) are in the live guest screen's
 * pixels. Swift maps view points through the current display layout. */
void winios_post_touch_down(int x, int y);
void winios_post_touch_move(int x, int y);
void winios_post_touch_up(int x, int y);

/* Key press bridge (VK codes: RETURN=0x0D SPACE=0x20 ESCAPE=0x1B).
 * down=1 press, down=0 release. */
void winios_post_key(int vk, int down);

/* Text-only paste: one Unicode scalar, optionally represented by a US-layout
 * virtual key. Returns 0 when the queue is busy; retry without advancing.
 * Cancel invalidates text already queued, without discarding physical input. */
int winios_try_post_text(unsigned int scalar, int vk, int shift, int interval_ms);
void winios_cancel_text(void);

/* S2 desktop compositor placement. Called by the Swift presentation
 * placeholder (MetalBackedView) with its bounds in UIWindow coords —
 * the wine virtual desktop renders aspect-fit inside this frame, like
 * the games' Metal layer, instead of covering the whole phone screen.
 * Safe to call before or after the compositor exists; main-thread
 * dispatch inside. */
void winios_set_compositor_frame(double x, double y, double w, double h);
void winios_set_desktop_rect(double x, double y, double w, double h, int set);
/* TV / AirPlay (ExternalDisplay), main thread: put the compositor on the TV's
 * view (external = 1) or back on the phone window (external = 0). */
void winios_compositor_set_host(void *view, int external);
/* Scaling filter override for compositor GDI and Metal layers:
 * -1 = default (linear Metal, nearest GDI), 0 = linear, 1 = nearest. */
void winios_set_layer_filter(int mode);

/* S2 trackpad pointer. (x, y) are ABSOLUTE wine-desktop pixels (the
 * Swift trackpad engine owns the cursor position); flags are raw
 * MOUSEEVENTF_* combos; data carries the wheel delta for
 * MOUSEEVENTF_WHEEL. Events queue to the same ring the touch bridge
 * uses. A MOVE event also repositions the compositor's cursor layer. */
void winios_pointer(int x, int y, unsigned int flags, unsigned int data);

/* Reposition the rendered cursor arrow (desktop px). Usually implied
 * by winios_pointer(MOVE); exposed for initial placement. */
void winios_cursor_move(int x, int y);

/* Library front end hooks. How many GDI window images the desktop
 * compositor has shown (a desktop session's first frame); hide or show the
 * compositor view (1 when there was one to change); and a window point
 * (points, main thread) to desktop pixels through the compositor's own
 * mapping (0 when there is no desktop). */
unsigned long long winios_surface_present_count(void);
/* Main thread: a visible, on-screen GDI/CEF window has received image content.
 * Creating a layer or a swapchain, or a hidden window repaint, is not a frame. */
int winios_window_has_visible_frame(unsigned long long hwnd);
/* Main thread: Explorer initialized its launchers and its desktop has painted
 * after that point. The compositor backdrop alone never satisfies this. */
int winios_desktop_is_ready(void);
int winios_compositor_set_hidden(int hidden);

/* Game-mode windows (Winios.m). The window a game session's swapchain
 * presents from (IOSDisplayShim) is never drawn as a GDI window; a Wine
 * session start clears the overlay. */
void winios_note_game_metal_hwnd(void *hwnd);
/* cover-window: the OpenGL presenter took the game layer (WiniosGL.m). */
void winios_note_game_picture(void);
void winios_session_reset(void);
/* Session worker, after effective env config is applied. Independent of the
 * first-frame census; 0 also cancels its timer and invalidates queued samples. */
void winios_surface_stats_configure(int enabled);
/* Separate allocation sampler, controlled by MADEIRA_STEAM_ALLOC_STATS. */
void winios_allocation_stats_configure(int enabled);
/* Independent finite CEF PC capture; prepare on App.init's main thread. */
void winios_hotspot_prepare(void);
void winios_hotspot_stop(void);
void winios_compile_reason_stop(void);
/* Ends a Dock session: explorer's desktop is asked to close (its own thread posts WM_CLOSE). */
void winios_close_desktop(void);
int winios_desktop_point_from_window(double wx, double wy, int *px, int *py);
/* Main thread: the client rectangle shown by the direct-mode Metal layer.
 * Returns 0 in desktop mode, for launcher dialogs, or before a valid frame. */
int winios_game_client_rect(int *x, int *y, int *w, int *h);

/* Top-level window census, for the starting screen of a Madeira Dock start
 * (DockStartScreen.swift). A Dock start is a desktop session, and the
 * starting screen used to go away on the desktop's first GDI frame, so the
 * user watched the Dock host's console window instead of the game. The app
 * keeps the starting screen until a window of the started game is up, and
 * needs to know, per top-level window: is it shown, how big, has it put a
 * frame on screen, does it have a title bar, and which program owns it.
 *
 * Fed from the driver hooks on the window's own Wine thread (WindowPosChanged,
 * the GDI flush, DestroyWindow, the desktop-mode swapchain), so nothing polls
 * win32u. Costs one atomic load per hook while off; the app turns it on only
 * for a Dock start's starting screen. `image` is the owning process's
 * executable path as the server recorded it, lower case, without the NT
 * "\??\" prefix ("" when it could not be read). Only top-level windows are
 * listed. */
#define WINIOS_CENSUS_MAX 64
#define WINIOS_CENSUS_IMAGE 264
struct winios_census_window {
    unsigned long long hwnd;
    int x, y, w, h;               /* visible rect, desktop pixels */
    unsigned int pid;             /* owning Windows process id, 0 = unknown */
    unsigned int presents;        /* GDI frames this window put on screen */
    unsigned char visible;        /* WS_VISIBLE, not minimized, non-empty rect */
    unsigned char metal;          /* a D3D swapchain presents into it (DXMT) */
    unsigned char shown_once;     /* has been shown at least once */
    unsigned char restore_sent;   /* born minimized; SC_RESTORE posted */
    unsigned char caption;        /* WS_CAPTION: a title bar (a message box or a dialog) */
    char image[WINIOS_CENSUS_IMAGE];
    unsigned short steam_title[96]; /* ephemeral, never logged */
};

/* Main thread. on=1 starts an empty census (and forgets cached process paths,
 * whose ids a new session may reuse); on=0 stops and empties it. on=2 ends a
 * running census but keeps the windows it knows and only goes on restoring a
 * window first shown minimized, for the rest of the session. */
void winios_window_census_enable(int on);
/* diagnostics bits: 1 legacy session logs, 2 bounded crash history. */
void winios_cs2_begin(int enabled, int diagnostics);
void winios_look_session(int enabled);
void winios_look_reader(int motion);
unsigned winios_look_poll(int allowed, int automatic, int gc);
void winios_look_choice(int mode);
int winios_look_pinned(void);
/* source is used only for aggregate counters. 0 finger, 1 GCMouse, 2 UIKit pointer. */
void winios_look_move(unsigned epoch, int dx, int dy, int source);
/* Independent of first-frame handoff. Main thread, once per library poll. */
void winios_cs2_diag_tick(void);
void winios_cs2_diag_end(int haveStatus, unsigned status);
/* Main thread: 0 waiting, 1 parked, 2 visible, 3 waiting for output. */
int winios_cs2_poll(int manual, unsigned long long *identity);
int madeira_child_report(char *buf, int len);

/* Own installer GUI thread -> host progress layer. percent=-1 is unknown.
 * blocked: 0 normal, 1 unknown page, 2 unexpected folder, 3 control failure,
 * 4 modal confirmation/error dialog. */
struct winios_steam_setup_progress { int step, percent, blocked; };
void winios_steam_setup_reset(void);
void winios_steam_setup_note(int step, int percent, int blocked);
void winios_steam_setup_snapshot(struct winios_steam_setup_progress *out);

/* Main thread. Copies up to `max` entries; returns how many were copied. */
int winios_window_census(struct winios_census_window *out, int max);

#ifdef __cplusplus
}
#endif

#endif

/* ml649: runtime diagnostic switch (defined in ntdll-unix/virtual_ios.c, which
 * links into the same Mach-O). Default OFF = quiet/fast. Toggling live lets
 * loud and quiet be compared inside ONE run, same scene, same thermal state —
 * something two separate builds can never give you. */
void madeira_set_diag_enabled(int on);
int  madeira_get_diag_enabled(void);
