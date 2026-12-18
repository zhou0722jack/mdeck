/* Count successful payload copies separately from message removal and
 * RID_HEADER / size probes. Never log the handle or payload. */
#define NtUserGetRawInputData wine_GetRawInputData
#define NtUserRegisterRawInputDevices wine_RegisterRawInputDevices
#include "../../wine/dlls/win32u/rawinput.c"
#undef NtUserRegisterRawInputDevices
#undef NtUserGetRawInputData
#include "../cs2_motion.h"

BOOL WINAPI NtUserRegisterRawInputDevices(const RAWINPUTDEVICE *devices, UINT count, UINT size)
{
    BOOL success = wine_RegisterRawInputDevices(devices, count, size);
    /* Wine may stop validating at the first invalid item. Never walk an
     * unchecked array on failure, or change the caller's last error. */
    if (!success) winios_look_registration(GetCurrentProcessId(), 0, 0, 0);
    else for (UINT i = 0; i < count; i++)
    {
        const RAWINPUTDEVICE *d = devices + i;
        if (d->usUsagePage == HID_USAGE_PAGE_GENERIC && (!d->usUsage || d->usUsage == HID_USAGE_GENERIC_MOUSE))
            winios_look_registration(GetCurrentProcessId(), d->dwFlags, wine_server_user_handle(d->hwndTarget), 1);
    }
    return success;
}

UINT WINAPI NtUserGetRawInputData(HRAWINPUT handle, UINT command, void *data, UINT *size, UINT header)
{
    UINT ret = wine_GetRawInputData(handle, command, data, size, header);
    if (ret && ret != ~0u && command == RID_INPUT && data &&
        (get_user_thread_info()->rawinput->flags & CS2_LOOK_PACKET))
        winios_look_count(LOOK_RAW_DATA);
    return ret;
}
