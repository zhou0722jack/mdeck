#pragma once

/* Private send_hardware_message request. Only a pure MOVE uses mouse.data
 * for the epoch. Strip it before Wine synthesizes any user-visible data. */
#define SEND_HWMSG_CS2_LOOK 0x02
/* Private hardware_msg_data flag. lparam carries the epoch until win32u
 * replaces it with client coordinates or the raw handle. */
#define CS2_LOOK_PACKET 0x40000000u
/* Read-only set_cursor request to refresh foreground registration while idle. */
#define CS2_LOOK_READER 0x40000000u
enum look_hidden { LOOK_HIDDEN = 1, LOOK_NULL = 2, LOOK_TRANSPARENT = 4 };
enum look_stage {
    LOOK_TOUCH, LOOK_MOUSE, LOOK_UIKIT, LOOK_MERGE, LOOK_DROP, LOOK_SENT,
    LOOK_SERVER, LOOK_REGISTERED, LOOK_TARGET, LOOK_EXCLUSIVE,
    LOOK_RAW_QUEUE, LOOK_RAW_MSG, LOOK_RAW_DATA, LOOK_RAW_BUFFER,
    LOOK_MOVE_QUEUE, LOOK_MOVE_MSG, LOOK_CURSOR, LOOK_WARP,
    LOOK_REGISTER, LOOK_REMOVE, LOOK_REG_FAIL, LOOK_CLIP, LOOK_UNCLIP, LOOK_CENTER,
    LOOK_PACK_LIMIT, LOOK_STAGES
};
void winios_look_count(enum look_stage stage);
int winios_look_enabled(void);
void winios_look_registration(unsigned pid, unsigned flags, unsigned target, int success);
void winios_look_clip(unsigned pid, unsigned hwnd, int released);
void winios_look_signal(unsigned pid, unsigned hwnd, int raw, int warp, int x, int y);
int winios_look_active(unsigned epoch, unsigned pid, unsigned hwnd);
int winios_look_position(unsigned epoch, unsigned pid, unsigned hwnd,
                         int *x, int *y, int dx, int dy, int warp);
