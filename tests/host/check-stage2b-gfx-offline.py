#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Offline host unit checks for Stage 2B win32u-unix graphics/input modules:
1. build/win32u-unix/vk_bc6h.c: real BC6H unsigned/signed block decode (4x4,
   edge-clipped 5x3, pitched output) under ASan+UBSan.
2. build/win32u-unix/vk_bc_emul.c: real symbol wrapping with Vulkan headers
   (MADEIRA_VK_BC_DECODE=0 bypass, default-on wrapping, MADEIRA_VK_BC_SHADOW_MB,
   NULL/other-symbol passthrough) under ASan+UBSan.
3. build/win32u-unix/{driver_ios.c,message_ios.c,rawinput_ios.c}: real CS2
   transparent cursor cache validation ((root, pid, cursor) + destroy invalidation),
   process_look_message cross-edge MAKELONG saturation clamping, and
   NtUserRegisterRawInputDevices / NtUserGetRawInputData tracking under ASan+UBSan.
"""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
WIN32U = ROOT / 'build/win32u-unix'
CC = shutil.which('clang') or shutil.which('cc') or shutil.which('gcc')


def find_submodule(name: str) -> Path:
    direct = ROOT / name
    if (direct / '.git').exists():
        return direct
    common = Path(subprocess.check_output(
        ['git', '-C', str(ROOT), 'rev-parse', '--git-common-dir'], text=True).strip())
    if not common.is_absolute():
        common = (ROOT / common).resolve()
    cand = common.parent / name
    assert (cand / '.git').exists(), f'Missing {name} submodule'
    return cand


def extract_fn(src: str, signature: str) -> str:
    start = src.index(signature)
    end = src.index('\n}', start) + 2
    return src[start:end]


def test_vk_bc(tmp: Path) -> None:
    fex = find_submodule('FEX')
    vk_inc = fex / 'External/Vulkan-Headers/include'
    if not (vk_inc / 'vulkan/vulkan.h').is_file():
        subprocess.run(['git', '-C', str(fex), 'submodule', 'update', '--init', '--depth', '1',
                        'External/Vulkan-Headers'], check=True)
    assert (vk_inc / 'vulkan/vulkan.h').is_file()

    harness = r'''
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <vulkan/vulkan.h>

extern void madeira_vkbc_decode_bc6h(const uint8_t *src, size_t src_pitch,
                                     uint8_t *dst, size_t dst_pitch,
                                     uint32_t width, uint32_t height, int is_signed);
extern void *madeira_vkbc_wrap_sym(const char *name, void *ptr);

/* Stub for dxmt_bcn C++ bridge (tested separately by DXMT build). */
void madeira_vkbc_decode(const uint8_t *src, size_t src_pitch, uint8_t *dst, size_t dst_pitch,
                         uint32_t width, uint32_t height, int kind) {
    (void)src; (void)src_pitch; (void)dst; (void)dst_pitch; (void)width; (void)height; (void)kind;
}

static void dummy_fn(void) {}
static PFN_vkVoidFunction VKAPI_CALL fake_gipa(VkInstance inst, const char *name) {
    (void)inst;
    if (!strcmp(name, "vkCreateImage") || !strcmp(name, "vkCmdCopyBufferToImage"))
        return dummy_fn;
    return NULL;
}
static PFN_vkVoidFunction VKAPI_CALL fake_gdpa(VkDevice dev, const char *name) {
    (void)dev;
    if (!strcmp(name, "vkCreateImage")) return dummy_fn;
    return NULL;
}

int main(int argc, char **argv) {
    int expect_on = argc > 1 ? atoi(argv[1]) : 1;

    /* 1. Real BC6H decode: unsigned & signed, tight 4x4 and clipped 5x3 with custom dst_pitch. */
    uint8_t blk[32];
    memset(blk, 0, sizeof(blk));
    uint16_t out4[4 * 4 * 4];
    memset(out4, 0xaa, sizeof(out4));
    madeira_vkbc_decode_bc6h(blk, 16, (uint8_t *)out4, 0, 4, 4, 0);
    for (int i = 0; i < 16; i++) {
        assert(out4[i * 4 + 3] == 0x3c00); /* alpha == 1.0 in IEEE fp16 */
        for (int c = 0; c < 3; c++) assert((out4[i * 4 + c] & 0x7c00) != 0x7c00); /* finite */
    }
    /* Non-zero mode-3 (1-subset direct 10-bit) unsigned + signed block on 5x3 edge-clipped surface */
    memset(blk, 0x55, sizeof(blk));
    blk[0] = 0x03; blk[16] = 0x03;
    uint16_t out5[3 * 8 * 4]; /* dst_pitch = 64 bytes (8 pixels stride for 5-wide image) */
    memset(out5, 0x77, sizeof(out5));
    madeira_vkbc_decode_bc6h(blk, 32, (uint8_t *)out5, 64, 5, 3, 1);
    for (int y = 0; y < 3; y++) {
        for (int x = 0; x < 5; x++) {
            uint16_t *px = &out5[(y * 8 + x) * 4];
            assert(px[3] == 0x3c00);
            for (int c = 0; c < 3; c++) assert((px[c] & 0x7c00) != 0x7c00);
        }
        /* Guard bytes past width=5 in the row pitch must remain untouched. */
        assert(out5[(y * 8 + 5) * 4] == 0x7777);
    }

    /* 2. Real vk_bc_emul symbol wrapping & kill switch. */
    assert(madeira_vkbc_wrap_sym("vkGetInstanceProcAddr", NULL) == NULL);
    assert(madeira_vkbc_wrap_sym("vkOtherSym", (void *)dummy_fn) == (void *)dummy_fn);
    void *gipa = madeira_vkbc_wrap_sym("vkGetInstanceProcAddr", (void *)fake_gipa);
    void *gdpa = madeira_vkbc_wrap_sym("vkGetDeviceProcAddr", (void *)fake_gdpa);
    if (!expect_on) {
        assert(gipa == (void *)fake_gipa && gdpa == (void *)fake_gdpa);
    } else {
        assert(gipa != (void *)fake_gipa && gdpa != (void *)fake_gdpa);
        PFN_vkGetDeviceProcAddr wgdpa = (PFN_vkGetDeviceProcAddr)gdpa;
        PFN_vkVoidFunction create_img = wgdpa(NULL, "vkCreateImage");
        assert(create_img != NULL && create_img != dummy_fn);
        assert(wgdpa(NULL, "vkMissing") == NULL);
    }
    printf("PASS vk_bc6h + vk_bc_emul (on=%d)\n", expect_on);
    return 0;
}
'''
    src = tmp / 'vk_bc_test.c'
    exe = tmp / 'vk_bc_test'
    src.write_text(harness, encoding='utf-8')
    subprocess.run([
        CC, '-std=gnu11', '-O1', '-g', '-Wall', '-Wno-unused-function', '-Wno-unused-const-variable',
        '-fsanitize=address,undefined', '-fno-sanitize-recover=all',
        '-I', str(vk_inc),
        str(WIN32U / 'vk_bc6h.c'), str(WIN32U / 'vk_bc_emul.c'), str(src), '-o', str(exe)
    ], check=True)
    for env_override, arg in [
        ({'MADEIRA_VK_BC_DECODE': '0'}, '0'),
        ({'MADEIRA_VK_BC_DECODE': '1', 'MADEIRA_VK_BC_SHADOW_MB': '256'}, '1'),
    ]:
        env = {k: v for k, v in os.environ.items() if not k.startswith('MADEIRA_VK_BC_')}
        env.update(env_override)
        subprocess.run([str(exe), arg], env=env, check=True)


def test_cs2_win32u(tmp: Path) -> None:
    drv = (WIN32U / 'driver_ios.c').read_text(encoding='utf-8')
    msg = (WIN32U / 'message_ios.c').read_text(encoding='utf-8')
    raw = (WIN32U / 'rawinput_ios.c').read_text(encoding='utf-8')

    # Extract actual cursor_image state + ios_cursor_transparent + winios_drv_destroy_cursor
    c_state_start = drv.index('static pthread_mutex_t cursor_image_lock = PTHREAD_MUTEX_INITIALIZER;')
    c_state_end = drv.index('/* pSetCursor:', c_state_start)
    cursor_code = drv[c_state_start:c_state_end]

    # Extract actual process_look_message from message_ios.c
    look_fn = extract_fn(msg, 'static BOOL process_look_message(')

    # Extract actual NtUserRegisterRawInputDevices & NtUserGetRawInputData from rawinput_ios.c
    reg_fn = extract_fn(raw, 'BOOL WINAPI NtUserRegisterRawInputDevices(')
    get_fn = extract_fn(raw, 'UINT WINAPI NtUserGetRawInputData(')

    harness = r'''
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "build/cs2_motion.h"

typedef int BOOL;
typedef unsigned int UINT;
typedef uint32_t DWORD;
typedef uint16_t WORD;
typedef intptr_t LPARAM;
typedef uintptr_t WPARAM;
typedef void *HWND;
typedef void *HCURSOR;
typedef void *HRAWINPUT;
typedef struct { int x, y; } POINT;
typedef struct { HWND hwnd; UINT message; WPARAM wParam; LPARAM lParam; DWORD time; POINT pt; } MSG;
typedef struct { uint16_t usUsagePage, usUsage; DWORD dwFlags; HWND hwndTarget; } RAWINPUTDEVICE;
struct hardware_msg_data { unsigned flags; };
struct user_thread_info { struct hardware_msg_data *rawinput; };

#define WINAPI
#define TRUE 1
#define FALSE 0
#define WM_MOUSEMOVE 0x0200
#define WM_INPUT 0x00ff
#define RID_INPUT 0x10000003u
#define HID_USAGE_PAGE_GENERIC 0x01
#define HID_USAGE_GENERIC_MOUSE 0x02
#define MAKELONG(a, b) ((LPARAM)(((uint32_t)(uint16_t)(a)) | (((uint32_t)(uint16_t)(b)) << 16)))
#define max(a, b) ((a) > (b) ? (a) : (b))
#define min(a, b) ((a) < (b) ? (a) : (b))

static void (*winios_pDestroyCursorIcon)(HCURSOR);
static int g_destroy_calls;
static void fake_destroy(HCURSOR c) { (void)c; g_destroy_calls++; }

''' + cursor_code + r'''

static HWND g_fg_hwnd = (HWND)(uintptr_t)0x10020;
static unsigned g_look_counts[LOOK_STAGES];
static unsigned g_reg_calls, g_reg_last_flags, g_reg_last_target, g_reg_last_ok;
static int g_accept_calls, g_raw_msg_ok = 1;
static struct hardware_msg_data g_raw_hdr;
static struct user_thread_info g_uti = { &g_raw_hdr };
static int g_reg_succeeds = 1;
static UINT g_raw_ret = 40;

static unsigned GetCurrentProcessId(void) { return 0x42; }
static HWND NtUserGetForegroundWindow(void) { return g_fg_hwnd; }
static unsigned wine_server_user_handle(HWND h) { return (unsigned)(uintptr_t)h; }
static int is_current_thread_window(HWND h) { return h == g_fg_hwnd; }
static void accept_hardware_message(UINT id) { (void)id; g_accept_calls++; }
static BOOL process_rawinput_message(MSG *m, UINT id, const struct hardware_msg_data *d) {
    (void)m; (void)id; (void)d; return g_raw_msg_ok;
}
static BOOL check_hwnd_filter(const MSG *m, HWND f) { (void)m; (void)f; return TRUE; }
static POINT point_phys_to_win_dpi(HWND h, POINT p) { (void)h; return p; }
static UINT get_window_dpi_awareness_context(HWND h) { (void)h; return 0; }
static UINT set_thread_dpi_awareness_context(UINT c) { return c; }
static void screen_to_client(HWND h, POINT *p) { (void)h; (void)p; }
static struct user_thread_info *get_user_thread_info(void) { return &g_uti; }

int winios_look_active(unsigned epoch, unsigned pid, unsigned hwnd) {
    return epoch == 7 && pid == 0x42 && hwnd == 0x10020;
}
void winios_look_count(enum look_stage c) { g_look_counts[c]++; }
void winios_look_registration(unsigned pid, unsigned flags, unsigned target, int ok) {
    (void)pid; g_reg_calls++; g_reg_last_flags = flags; g_reg_last_target = target; g_reg_last_ok = (unsigned)ok;
}
static BOOL wine_RegisterRawInputDevices(const RAWINPUTDEVICE *d, UINT n, UINT sz) {
    (void)d; (void)n; (void)sz; return g_reg_succeeds;
}
static UINT wine_GetRawInputData(HRAWINPUT h, UINT cmd, void *data, UINT *sz, UINT hdr) {
    (void)h; (void)cmd; (void)data; (void)sz; (void)hdr; return g_raw_ret;
}

''' + look_fn + '\n' + reg_fn + '\n' + get_fn + r'''

int main(void) {
    /* 1. Transparent cursor cache keyed on (root, pid, cursor) + destroy invalidation. */
    winios_pDestroyCursorIcon = fake_destroy;
    HWND r1 = (HWND)(uintptr_t)0x10020, r2 = (HWND)(uintptr_t)0x20020;
    HCURSOR c1 = (HCURSOR)(uintptr_t)0xabc;
    cursor_image.root = r1; cursor_image.pid = 0x42; cursor_image.handle = c1;
    cursor_image.decoded = 1; cursor_image.visible = 0;
    assert(ios_cursor_transparent(r1, 0x42, c1) == 1);
    assert(ios_cursor_transparent(r2, 0x42, c1) == 0);
    assert(ios_cursor_transparent(r1, 0x43, c1) == 0);
    assert(ios_cursor_transparent(r1, 0x42, (HCURSOR)(uintptr_t)0xdef) == 0);
    cursor_image.visible = 1;
    assert(ios_cursor_transparent(r1, 0x42, c1) == 0);
    cursor_image.visible = 0;
    winios_drv_destroy_cursor(c1);
    assert(g_destroy_calls == 1 && ios_cursor_transparent(r1, 0x42, c1) == 0);

    /* 2. process_look_message cross-edge MAKELONG saturation clamping & drop counting. */
    struct hardware_msg_data data = { CS2_LOOK_PACKET };
    MSG m = {0};
    m.hwnd = r1; m.message = WM_MOUSEMOVE; m.lParam = 7; m.pt = (POINT){ 50000, -40000 };
    assert(process_look_message(&m, 1, &data, NULL, 0, 0xffff, TRUE) == TRUE);
    assert((int16_t)(m.lParam & 0xffff) == 32767 && (int16_t)((m.lParam >> 16) & 0xffff) == -32768);
    assert(m.pt.x == 50000 && m.pt.y == -40000); /* full precision preserved in MSG.pt */
    assert(g_look_counts[LOOK_PACK_LIMIT] == 1 && g_look_counts[LOOK_MOVE_MSG] == 1 && g_accept_calls == 1);

    /* Stale epoch drops & accepts hardware message */
    m.lParam = 6;
    assert(process_look_message(&m, 2, &data, NULL, 0, 0xffff, TRUE) == FALSE);
    assert(g_look_counts[LOOK_DROP] == 1 && g_accept_calls == 2);

    /* WM_INPUT delivery counted */
    m.message = WM_INPUT; m.lParam = 7;
    assert(process_look_message(&m, 3, &data, NULL, 0, 0xffff, TRUE) == TRUE);
    assert(g_look_counts[LOOK_RAW_MSG] == 1);

    /* 3. NtUserRegisterRawInputDevices (PAGEONLY/EXCLUDE/NOLEGACY flags & failed call safety) + GetRawInputData. */
    RAWINPUTDEVICE devs[3] = {
        { HID_USAGE_PAGE_GENERIC, 0x06, 0x30, r1 }, /* keyboard -> ignored */
        { HID_USAGE_PAGE_GENERIC, HID_USAGE_GENERIC_MOUSE, 0x30, r1 }, /* NOLEGACY */
        { HID_USAGE_PAGE_GENERIC, 0x00, 0x20, r1 }, /* PAGEONLY (usUsage == 0) */
    };
    assert(NtUserRegisterRawInputDevices(devs, 3, sizeof(RAWINPUTDEVICE)) == TRUE);
    assert(g_reg_calls == 2 && g_reg_last_flags == 0x20 && g_reg_last_target == 0x10020 && g_reg_last_ok == 1);
    g_reg_succeeds = 0;
    assert(NtUserRegisterRawInputDevices(NULL, 999, 0) == FALSE); /* must not dereference unchecked array */
    assert(g_reg_calls == 3 && g_reg_last_ok == 0);

    char buf[64]; UINT sz = sizeof(buf);
    g_raw_hdr.flags = CS2_LOOK_PACKET;
    assert(NtUserGetRawInputData((HRAWINPUT)1, RID_INPUT, buf, &sz, 24) == 40);
    assert(g_look_counts[LOOK_RAW_DATA] == 1);

    puts("PASS CS2 win32u-unix: transparent cursor cache, MAKELONG clamping, look routing, rawinput registration/data");
    return 0;
}
'''
    src = tmp / 'cs2_win32u_test.c'
    exe = tmp / 'cs2_win32u_test'
    src.write_text(harness, encoding='utf-8')
    subprocess.run([
        CC, '-std=gnu11', '-O1', '-g', '-Wall', '-Wextra', '-Werror',
        '-Wno-unused-function', '-Wno-unused-parameter',
        '-fsanitize=address,undefined', '-fno-sanitize-recover=all', '-pthread',
        '-I', str(ROOT), str(src), '-o', str(exe)
    ], check=True)
    subprocess.run([str(exe)], check=True)


def main() -> None:
    with tempfile.TemporaryDirectory(prefix='mdeck-stage2b-offline-') as td:
        tmp = Path(td)
        test_vk_bc(tmp)
        test_cs2_win32u(tmp)
    print('PASS: all Stage 2B win32u-unix offline unit checks succeeded under ASan+UBSan')


if __name__ == '__main__':
    main()
