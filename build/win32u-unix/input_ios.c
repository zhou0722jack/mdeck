/* Keep Wine's internal cursor queries (including the foreground sampler)
 * on the real desktop. Only the foreground client's syscall sees motion. */
#define NtUserGetCursorPos desktop_GetCursorPos
#include "../../wine/dlls/win32u/input.c"
#undef NtUserGetCursorPos
#include "../cs2_motion.h"

BOOL WINAPI NtUserGetCursorPos(POINT *pt)
{
    if (!desktop_GetCursorPos(pt)) return FALSE;
    unsigned pid = GetCurrentProcessId();
    HWND active = NtUserGetForegroundWindow();
    unsigned hwnd = wine_server_user_handle(active);
    if (!winios_look_active(0, pid, hwnd)) return TRUE;
    GUITHREADINFO gui = { .cbSize = sizeof(gui) };
    if (!NtUserGetGUIThreadInfo(0, &gui) || gui.hwndActive != active || !gui.hwndFocus ||
        NtUserGetAncestor(gui.hwndFocus, GA_ROOT) != active ||
        (gui.flags & (GUI_INMENUMODE | GUI_INMOVESIZE | GUI_POPUPMENUMODE | GUI_SYSTEMMENUMODE))) return TRUE;
    RECT r = {pt->x, pt->y, pt->x, pt->y};
    r = map_rect_virt_to_raw(r, get_thread_dpi());
    int x = r.left, y = r.top;
    if (winios_look_position(0, pid, hwnd, &x, &y, 0, 0, 0))
    {
        r = (RECT){x, y, x, y};
        r = map_rect_raw_to_virt(r, get_thread_dpi());
        *pt = (POINT){r.left, r.top};
        winios_look_count(LOOK_CURSOR);
    }
    return TRUE;
}
