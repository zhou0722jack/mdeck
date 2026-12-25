#!/usr/bin/env python3
"""Offline host verification for Stage 2C (Winios, HardwareInput, DonorPool,
JITAllocator, WineProcessBridge) on Linux and macOS without requiring Xcode/Metal SDK."""
from pathlib import Path
import ast
import os
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
APP = ROOT / "app/Madeira"
WINIOS = APP / "Winios"
CC = [os.environ["CC"]] if os.environ.get("CC") else (["xcrun", "clang"] if shutil.which("xcrun") else ["clang"])
SWIFTC = [os.environ["SWIFTC"]] if os.environ.get("SWIFTC") else (["xcrun", "swiftc"] if shutil.which("xcrun") else ["swiftc"])

failures = []


def check(cond, msg):
    if cond:
        print(f"PASS: {msg}")
    else:
        print(f"FAIL: {msg}", file=sys.stderr)
        failures.append(msg)


def section(src, start, end):
    i = src.index(start)
    return src[i:src.index(end, i)]


def test_framegen_ios_sdk():
    if not shutil.which("xcrun"):
        return
    # @available guards the OS at runtime, but older SDKs must also parse the file.
    sdk = subprocess.check_output(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], text=True).strip()
    subprocess.run(["xcrun", "--sdk", "iphoneos", "clang", "-target", "arm64-apple-ios18.0",
                    "-isysroot", sdk, "-fobjc-arc", "-fblocks", "-fmodules", "-fsyntax-only",
                    str(WINIOS / "MadeiraFrameGen.m")], check=True)
    print("PASS: MadeiraFrameGen.m compiles against the iPhoneOS SDK")


def test_winios_cursor(tmp):
    harness = tmp / "test_cursor.c"
    harness.write_text(r'''
#include "WiniosCursor.h"
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdio.h>

static atomic_int g_notifies;
static void on_notify(void) { atomic_fetch_add(&g_notifies, 1); }

static void *reader_worker(void *arg) {
    (void)arg;
    for (unsigned i = 0; i < 4000; i++) {
        winios_direct_cursor_reader((i % 8) | 0xF0u);
        winios_direct_cursor_pos((int)(i % 1280), (int)(i % 720));
    }
    return NULL;
}

int main(void) {
    struct winios_direct_cursor_state st = {0};
    /* Inert before enable */
    winios_direct_cursor_reader(WINIOS_READER_RAW_CAPTURE | WINIOS_READER_RAW);
    winios_direct_cursor_get(&st);
    assert(st.reader == 0 && st.reports == 0 && atomic_load(&g_notifies) == 0);

    winios_direct_cursor_enable(on_notify);
    /* Mask out unknown bits; notify only on change */
    winios_direct_cursor_reader(WINIOS_READER_RAW_CAPTURE | 0xFF00u);
    assert(atomic_load(&g_notifies) == 1);
    winios_direct_cursor_get(&st);
    assert(st.reader == WINIOS_READER_RAW_CAPTURE && st.reports == 1);

    /* Identical flags must NOT notify or bump reports */
    winios_direct_cursor_reader(WINIOS_READER_RAW_CAPTURE);
    winios_direct_cursor_get(&st);
    assert(st.reader == WINIOS_READER_RAW_CAPTURE && st.reports == 1 && atomic_load(&g_notifies) == 1);

    /* Change to ll-hook + raw notifies */
    winios_direct_cursor_reader(WINIOS_READER_LL_HOOK | WINIOS_READER_RAW);
    assert(atomic_load(&g_notifies) == 2);
    winios_direct_cursor_get(&st);
    assert(st.reader == (WINIOS_READER_LL_HOOK | WINIOS_READER_RAW) && st.reports == 2);

    /* Clear back to 0 notifies */
    winios_direct_cursor_reader(0);
    assert(atomic_load(&g_notifies) == 3);
    winios_direct_cursor_get(&st);
    assert(st.reader == 0 && st.reports == 3);

    /* Concurrent stress across reader + pos + snapshot */
    pthread_t t1, t2;
    pthread_create(&t1, NULL, reader_worker, NULL);
    pthread_create(&t2, NULL, reader_worker, NULL);
    for (int i = 0; i < 2000; i++) {
        winios_direct_cursor_get(&st);
        assert((st.reader & ~(WINIOS_READER_RAW_CAPTURE | WINIOS_READER_LL_HOOK | WINIOS_READER_RAW)) == 0);
    }
    pthread_join(t1, NULL);
    pthread_join(t2, NULL);
    puts("cursor reader ok");
    return 0;
}
''')
    exe = tmp / "test_cursor"
    subprocess.run([*CC, "-std=c11", "-Wall", "-Wextra", "-Werror",
                    "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
                    "-I", str(WINIOS), str(WINIOS / "WiniosCursor.c"), str(harness),
                    "-lpthread", "-o", str(exe)], check=True)
    res = subprocess.run([str(exe)], capture_output=True, text=True, check=True)
    check("cursor reader ok" in res.stdout, "WiniosCursor.c winios_direct_cursor_reader compiles & passes under ASan/UBSan")


def test_winios_ring(tmp):
    winios_m = (WINIOS / "Winios.m").read_text()
    ring_src = section(winios_m, "#define WINIOS_RING_SIZE", "static void winios_game_cursor_touch(int x, int y);")
    harness = tmp / "test_ring.c"
    harness.write_text(r'''
#include <assert.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#define LOOK_MERGE 0
#define LOOK_DROP  1
static unsigned g_merges, g_drops;
static void winios_look_count(int stage) { if (stage == LOOK_MERGE) g_merges++; else g_drops++; }
static double CACurrentMediaTime(void) { return 1.0; }
static void winios_drv_post_text(unsigned s, unsigned short vk, int shift) { (void)s; (void)vk; (void)shift; }
''' + ring_src + r'''
static unsigned q_len(void) { return (g_input_q.head + WINIOS_RING_SIZE - g_input_q.tail) % WINIOS_RING_SIZE; }
int main(void) {
    int expect_keep = !(getenv("MADEIRA_QUEUE_KEEP_UPS") && getenv("MADEIRA_QUEUE_KEEP_UPS")[0] == '0');
    /* 1. Fill ring with pure mouse moves */
    for (int i = 0; i < WINIOS_RING_SIZE - 1; i++)
        winios_q_push_ev(WINIOS_EV_MOUSE, i, 0, 0x8001, 0);
    assert(q_len() == WINIOS_RING_SIZE - 1);
    /* Extra pure move drops when full */
    winios_q_push_ev(WINIOS_EV_MOUSE, 999, 0, 0x8001, 0);
    assert(g_input_q.buf[(g_input_q.head + WINIOS_RING_SIZE - 1) % WINIOS_RING_SIZE].x == WINIOS_RING_SIZE - 2);
    /* Button-up & key-up behavior */
    winios_q_push_ev(WINIOS_EV_MOUSE, 5, 6, 0x4, 0); /* LEFTUP */
    winios_q_push_ev(WINIOS_EV_KEY, 0x41, 0, KEYEVENTF_KEYUP, 0);
    if (expect_keep) {
        assert(g_input_q.buf[(g_input_q.head + WINIOS_RING_SIZE - 2) % WINIOS_RING_SIZE].flags == 0x4);
        assert(g_input_q.buf[(g_input_q.head + WINIOS_RING_SIZE - 1) % WINIOS_RING_SIZE].type == WINIOS_EV_KEY);
        assert(g_input_q.buf[g_input_q.tail].x == 2); /* two oldest pure moves evicted */
    } else {
        assert(g_input_q.buf[g_input_q.tail].x == 0);
        assert(g_input_q.buf[(g_input_q.head + WINIOS_RING_SIZE - 1) % WINIOS_RING_SIZE].x == WINIOS_RING_SIZE - 2);
    }
    /* 2. Ring full of non-move events (e.g. key downs): keep-ups drops oldest event instead of the up */
    g_input_q.head = g_input_q.tail = 0;
    for (int i = 0; i < WINIOS_RING_SIZE - 1; i++)
        winios_q_push_ev(WINIOS_EV_KEY, 0x30 + (i % 10), 0, 0, 0);
    winios_q_push_ev(WINIOS_EV_KEY, 0x57, 0, KEYEVENTF_KEYUP, 0);
    if (expect_keep) {
        assert(g_input_q.buf[(g_input_q.head + WINIOS_RING_SIZE - 1) % WINIOS_RING_SIZE].x == 0x57);
        assert(g_input_q.buf[(g_input_q.head + WINIOS_RING_SIZE - 1) % WINIOS_RING_SIZE].flags == KEYEVENTF_KEYUP);
    }
    /* 3. WINIOS_EV_LOOK coalescing preserves 16-slot button-up reserve */
    g_input_q.head = g_input_q.tail = 0;
    for (int i = 0; i < WINIOS_RING_SIZE + 20; i++)
        winios_q_push_ev(WINIOS_EV_LOOK, 3, -2, 1, 7);
    assert(q_len() == WINIOS_RING_SIZE - 16 && g_merges > 0);
    winios_q_push_ev(WINIOS_EV_KEY, 0x1b, 0, KEYEVENTF_KEYUP, 0);
    assert(q_len() == WINIOS_RING_SIZE - 15);
    puts("production ring ok");
    return 0;
}
''')
    exe = tmp / "test_ring"
    subprocess.run([*CC, "-std=c11", "-Wall", "-Wextra", "-Werror",
                    "-Wno-unused-function", "-Wno-unused-variable",
                    "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
                    str(harness), "-lpthread", "-o", str(exe)], check=True)
    for mode in ("1", "0"):
        env = dict(os.environ, MADEIRA_QUEUE_KEEP_UPS=mode)
        res = subprocess.run([str(exe)], env=env, capture_output=True, text=True, check=True)
        check("production ring ok" in res.stdout, f"Winios.m production winios_q_push_ev passes (MADEIRA_QUEUE_KEEP_UPS={mode})")


def test_hardware_input_swift(tmp):
    swift_src = (APP / "HardwareInput.swift").read_text()
    pure = section(swift_src, "// MARK: - Pure input mapping", "// MARK: - Device glue")
    harness = tmp / "test_hwinput.swift"
    harness.write_text("import Foundation\n" + pure + r'''
// 1. MouseReader flags & MADEIRA_POINTER_RAW_LOOK gating
assert(MouseReader.rawCapture == 0x1 && MouseReader.llHook == 0x2 && MouseReader.raw == 0x4)
assert(MouseReader.readsMotion(flags: 0, enabled: true, rawLook: true) == false)
assert(MouseReader.readsMotion(flags: MouseReader.rawCapture, enabled: true, rawLook: false) == true)
assert(MouseReader.readsMotion(flags: MouseReader.raw, enabled: true, rawLook: false) == false)
assert(MouseReader.readsMotion(flags: MouseReader.llHook, enabled: true, rawLook: false) == false)
assert(MouseReader.readsMotion(flags: MouseReader.raw, enabled: true, rawLook: true) == true)
assert(MouseReader.readsMotion(flags: MouseReader.llHook, enabled: true, rawLook: true) == true)
assert(MouseReader.readsMotion(flags: 0x7, enabled: false, rawLook: true) == false)
assert(MouseReader.describe(0) == "cursor")
assert(MouseReader.describe(0x5) == "raw-capture+raw")
assert(MouseReader.describe(0x7) == "raw-capture+ll-hook+raw")

// 2. PointerPolicy.cursorShown with readsMotion + hiddenAbsolute precedence
for desktop in [false, true] {
    assert(!PointerPolicy.cursorShown(desktop: desktop, directEnabled: true, reports: 1, shown: true, readsMotion: true))
    assert(PointerPolicy.cursorShown(desktop: desktop, directEnabled: true, reports: 1, shown: true, hiddenAbsolute: true, readsMotion: true))
    assert(PointerPolicy.cursorShown(desktop: desktop, directEnabled: true, reports: 1, shown: true, routingEnabled: false, readsMotion: true))
}

// 3. WheelAccumulator.flushRemainder
var wh = WheelAccumulator()
assert(wh.add(0, 0.4).isEmpty)
let flushed = wh.flushRemainder()
assert(flushed.count == 1 && flushed[0].flags == WheelAccumulator.wheel && flushed[0].delta == 120)
assert(wh.flushRemainder().isEmpty)
assert(wh.add(0, 0.2).isEmpty)
assert(wh.flushRemainder().isEmpty) // below 0.3 noise floor

// 4. MouseTuning env parsing & button swap
let def = MouseTuning { _ in nil }
assert(def.speed == 1.0 && def.stickSpeed == 1.0 && !def.invertY && !def.swapButtons && def.yFactor == 1)
let custom = MouseTuning { ["MADEIRA_MOUSE_SPEED": "9.0", "MADEIRA_STICK_MOUSE_SPEED": "0.01", "MADEIRA_MOUSE_INVERT_Y": "1", "MADEIRA_MOUSE_SWAP_BUTTONS": "1"][$0] }
assert(custom.speed == 4.0 && custom.stickSpeed == 0.1 && custom.invertY && custom.yFactor == -1 && custom.swapButtons)
assert(custom.swapped(.left) == .right && custom.swapped(.right) == .left && custom.swapped(.middle) == .middle)
assert(custom.swapped(0x2) == 0x8 && custom.swapped(0x10) == 0x4)

// 5. LockRefusedNotice
assert(LockRefusedNotice.shouldShow(enabled: true, requested: true, locked: false, active: true, shownThisGame: false))
assert(!LockRefusedNotice.shouldShow(enabled: true, requested: true, locked: true, active: true, shownThisGame: false))
assert(!LockRefusedNotice.shouldShow(enabled: true, requested: true, locked: false, active: true, shownThisGame: true))
print("swift stage2c pure ok")
''')
    exe = tmp / "test_hwinput"
    subprocess.run([*SWIFTC, str(harness), "-o", str(exe)], check=True)
    res = subprocess.run([str(exe)], capture_output=True, text=True, check=True)
    check("swift stage2c pure ok" in res.stdout, "HardwareInput.swift Stage 2C pure logic compiles & passes")

    # Full syntax parse of HardwareInput.swift
    subprocess.run([*SWIFTC, "-parse", str(APP / "HardwareInput.swift")], check=True)
    check(True, "swiftc -parse app/Madeira/HardwareInput.swift passes")

    # Glue invariants (anti-double-delta + no unported Stage 3/4 Swift symbols)
    check("winios_look_reader(readsMotion ? 1 : 0)" in swift_src, "HardwareInput feeds readsMotion into CS2Look via winios_look_reader")
    check("let readerKeepsMouse = !lookSession && readsMotion" in swift_src, "HardwareInput confines standalone readsMotion outside CS2 lookSession")
    check("if lookSession { return lookEpoch == 0 }" in swift_src, "CS2 lookSession keeps lookEpoch as single cursor/route truth")
    check("if let lookMove { winios_look_move(epoch, lookMove.dx, lookMove.dy, 1) }\n        else if r == .relative { postMotion(dx, -dy) }" in swift_src,
          "GCMouse motion sends through exactly one path (no double-delta)")
    check("SessionInput.pointer(" in swift_src and "else { winios_pointer(" in (APP / "SessionInput.swift").read_text(),
          "HardwareInput redirects session input with native fallback")
    check("DesktopKeys.postedKey(" in swift_src and "static func postedKey" in (APP / "DesktopKeys.swift").read_text(),
          "Command uses the desktop mapping for key-down and key-up")
    check("UIApplication.shared.phoneScenes" in swift_src and "var phoneScenes:" in (APP / "MadeiraApp.swift").read_text(),
          "Hardware input uses device scenes only")
    for banned in ("ObeliskLinux", "WCPStore"):
        check(banned not in swift_src, f"HardwareInput.swift does not reference unported Stage 3/4 symbol {banned}")


def test_jit_allocator_msm(tmp):
    jit_c = (APP / "JITAllocator.c").read_text()
    jit_h = (APP / "JITAllocator.h").read_text()
    msm_part = section(jit_c, "static char madeira_msm_note[200]", "__attribute__((noreturn, noinline)) static void madeira_msm_after_switch")
    harness = tmp / "test_msm.c"
    harness.write_text(r'''
#define _POSIX_C_SOURCE 200809L
#include <assert.h>
#include <fcntl.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
typedef unsigned long vm_address_t;
static char g_dir[512];
static int g_cfg_msm = 0;
static int madeira_cfg__dir(char *out, size_t cap) { snprintf(out, cap, "%s", g_dir); return 1; }
static int madeira_cfg_bool(const char *key, int dflt) {
    if (!strcmp(key, "main-stack-move")) return g_cfg_msm;
    return dflt;
}
''' + msm_part + r'''
int main(int argc, char **argv) {
    assert(argc == 2);
    snprintf(g_dir, sizeof(g_dir), "%s", argv[1]);
    char marker[600];
    snprintf(marker, sizeof(marker), "%s/main-stack-move.trying", g_dir);
    /* Default OFF */
    g_cfg_msm = 0;
    assert(madeira_main_stack_move_wanted() == 0);
    /* Enabled without marker -> wanted */
    g_cfg_msm = 1;
    assert(madeira_main_stack_move_wanted() == 1);
    /* Simulate crash leaving marker behind -> crash guard skips */
    int fd = open(marker, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    assert(fd >= 0); close(fd);
    assert(madeira_main_stack_move_wanted() == 0);
    assert(strstr(madeira_stack_move_note(), "crash guard") != NULL);
    /* Survived removes marker -> wanted again */
    madeira_stack_move_survived();
    assert(access(marker, F_OK) != 0);
    assert(madeira_main_stack_move_wanted() == 1);
    /* Turning config off also clears leftover marker */
    fd = open(marker, O_WRONLY | O_CREAT | O_TRUNC, 0644);
    assert(fd >= 0); close(fd);
    g_cfg_msm = 0;
    assert(madeira_main_stack_move_wanted() == 0);
    assert(access(marker, F_OK) != 0);
    puts("msm guard ok");
    return 0;
}
''')
    exe = tmp / "test_msm"
    subprocess.run([*CC, "-std=c11", "-Wall", "-Wextra", "-Werror",
                    "-Wno-unused-function", "-Wno-unused-variable",
                    "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
                    str(harness), "-o", str(exe)], check=True)
    res = subprocess.run([str(exe), str(tmp)], capture_output=True, text=True, check=True)
    check("msm guard ok" in res.stdout, "JITAllocator.c main-stack-move default-off & crash guard pass under ASan/UBSan")
    for sym in ("madeira_main_stack_move_wanted", "madeira_run_on_new_stack", "madeira_stack_move_note",
                "madeira_stack_move_survived", "madeira_pool_addr_probe", "madeira_early_win_occ",
                "madeira_early_region_placeholder", "madeira_early_region_release", "jit_entry_probe_bind"):
        check(sym in jit_h, f"JITAllocator.h declares {sym}")


def test_static_contracts():
    winios_m = (WINIOS / "Winios.m").read_text()
    winios_h = (WINIOS / "Winios.h").read_text()
    winios_gl = (WINIOS / "WiniosGL.m").read_text()
    mbg = (WINIOS / "MetalBackgroundGate.m").read_text()
    fg_m = (WINIOS / "MadeiraFrameGen.m").read_text()
    fsr_m = (WINIOS / "MadeiraFSR1.m").read_text()
    donor = (APP / "DonorPool.m").read_text()
    wpb_h = (APP / "WineProcessBridge.h").read_text()
    wpb_m = (APP / "WineProcessBridge.m").read_text()

    # Winios.m / WiniosCursor.c: no duplicate winios_direct_cursor_reader definition
    check("void winios_direct_cursor_reader(" not in winios_m, "Winios.m no longer defines stub winios_direct_cursor_reader")
    check("void winios_note_game_picture(void);" in winios_h and "void winios_note_game_picture(void)" in winios_m,
          "cover-window winios_note_game_picture wired in Winios.h/m")
    check("void winios_compositor_set_host(void *view, int external);" in winios_h and "void winios_compositor_set_host(" in winios_m,
          "winios_compositor_set_host wired in Winios.h/m")
    check("MADEIRA_COVER_WINDOW" in winios_m and "MADEIRA_DESKTOP_TREE_DUMP" in winios_m and "MADEIRA_QUEUE_KEEP_UPS" in winios_m,
          "Winios.m includes cover-window, desktop tree dump gating, and keep-ups")

    # MetalBackgroundGate.m + MadeiraFrameGen.m coordination
    check("void madeira_metal_gate_skip_system(int on)" in mbg and "/RenderBox.framework/" in mbg,
          "MetalBackgroundGate.m implements 215 RenderBox exclusion")
    check("g_fg_bg_inactive" in fg_m and "UIApplicationWillResignActiveNotification" in fg_m and "UIApplicationDidBecomeActiveNotification" in fg_m,
          "MadeiraFrameGen.m pauses DisplayLink & display commits while inactive")
    check(set(re.findall(r'getenv\("(\w+)"\)', fg_m)) == {"MADEIRA_FRAMEGEN", "MADEIRA_FRAMEGEN_ADAPTIVE_PACE", "MADEIRA_FRAMEGEN_DISP_INFLIGHT"}
          and fg_m.count("getenv(") == 5, "MadeiraFrameGen.m preserves exact 5 catalogued getenv() calls")
    fg_block = fg_m.split("// === MADEIRA_FRAMEGEN_MSL_BEGIN ===")[1].split("// === MADEIRA_FRAMEGEN_MSL_END ===")[0]
    fg_msl = "".join(ast.literal_eval(line.strip().removesuffix(";")) for line in fg_block.splitlines() if line.lstrip().startswith('"'))
    check(len(re.findall(r"(?:kernel|vertex|fragment)\s+\w+\s+(fg_\w+)\(", fg_msl)) == 14, "MadeiraFrameGen.m preserves all 14 MSL shaders")
    for k in ("fsr1_easu", "fsr1_rcas", "fsr1_flip_y", "fsr1_copy_vs", "fsr1_copy_fs",
              "scale_nearest", "scale_bilinear", "scale_area", "scale_bicubic", "scale_lanczos", "scale_nis"):
        check(k in fsr_m, f"MadeiraFSR1.m preserves kernel {k}")

    # WiniosGL.m
    check("void madeira_vk_frame_presented(const void *layer)" in winios_gl and "winios_note_game_picture();" in winios_gl,
          "WiniosGL.m adds Vulkan present counter and cover-window notification")
    check("madeira_fsr_encode_gl" in winios_gl and "madeira_fg_hook_present" in winios_gl and "madeira_fg_unwrap_offscreen_if_needed" in winios_gl,
          "WiniosGL.m preserves MadeiraFSR1 and MadeiraFrameGen hooks")

    # DonorPool.m
    check("MadeiraDonorPoolCollect(" in donor and "unsigned long long ObeliskLinuxDonorStart(" in donor
          and "void MadeiraMemoryPressureMonitorStart(void)" in donor and donor.count("dispatch_source_create(DISPATCH_SOURCE_TYPE_MEMORYPRESSURE") == 1,
          "DonorPool.m preserves unified pressure monitor and adds callback split + ObeliskLinuxDonorStart")

    # WineProcessBridge.{h,m}
    for sym in ("wine_open_link_requested", "wine_session_quit_asked", "wine_launched_exit_code", "wine_handed_to_steam"):
        check(sym in wpb_h and sym in wpb_m, f"WineProcessBridge declares & implements {sym}")
    for feat in ("MADEIRA_SYS32_FARM_PROBE", "madeira_prune_dead_farm_links", "madeira_link_extra_modules",
                 "madeira_link_optin_dlls", "madeira_link_dbgcore", "madeira_seed_winsxs_arm64_comctl",
                 "madeira_overlay_mfc_sysx64", "madeira_overlay_openal", "MADEIRA_AUDIO_MIX",
                 "MADEIRA_CFG_LOSSY_ENV", "MADEIRA_FLIGHT_GPU", "MADEIRA_VDCFG_PATH"):
        check(feat in wpb_m, f"WineProcessBridge.m includes Stage 2 backend feature {feat}")
    check("enum WCPStore" in (APP / "WCPStore.swift").read_text() and "WCPStore" not in wpb_h,
          "WCP importer exists and is independent of the native bridge header")
    check(wpb_m.count("madeira_wcp_stack(") == 3 and "madeira_wcp_stack" not in wpb_h,
          "D3D11 and D3D12 use the private WCP stack resolver")
    for banned in ("ObeliskLinux",):
        check(banned not in wpb_m and banned not in wpb_h, f"WineProcessBridge does not pull in Stage 3/4 symbol {banned}")


if __name__ == "__main__":
    test_framegen_ios_sdk()
    with tempfile.TemporaryDirectory(prefix="madeira-stage2c-") as td:
        tmp = Path(td)
        test_winios_cursor(tmp)
        test_winios_ring(tmp)
        test_hardware_input_swift(tmp)
        test_jit_allocator_msm(tmp)
        test_static_contracts()
    if failures:
        print(f"\n{len(failures)} Stage 2C check(s) FAILED", file=sys.stderr)
        sys.exit(1)
    print("\nALL Stage 2C offline checks PASSED")
