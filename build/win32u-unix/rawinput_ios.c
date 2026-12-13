/* Count successful payload copies separately from message removal and
 * RID_HEADER / size probes. Never log the handle or payload. */
#define NtUserGetRawInputData wine_GetRawInputData
#include "../../wine/dlls/win32u/rawinput.c"
#undef NtUserGetRawInputData
#include "../cs2_motion.h"

UINT WINAPI NtUserGetRawInputData(HRAWINPUT handle, UINT command, void *data, UINT *size, UINT header)
{
    UINT ret = wine_GetRawInputData(handle, command, data, size, header);
    if (ret && ret != ~0u && command == RID_INPUT && data &&
        (get_user_thread_info()->rawinput->flags & CS2_LOOK_PACKET))
        winios_look_count(LOOK_RAW_DATA);
    return ret;
}
