#!/usr/bin/env python3
"""Host regression tests for per-process P/E-core QoS scheduling & CEF spawn gate (proc_qos_ios.c)."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
ENV = dict(os.environ, DEVELOPER_DIR="/Applications/Xcode-beta.app/Contents/Developer")
SRC = ROOT / "build/ntdll-unix/proc_qos_ios.c"
LIB = ROOT / "app/Madeira/libntdll_unix.a"
STRINGS = ROOT / "app/Madeira/Localizable.xcstrings"

TEST_HARNESS = r'''
#include "proc_qos_ios.h"
#include <assert.h>
#include <pthread/qos.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static uint64_t g_clock_ns = 1000000000ULL;
static uint64_t test_clock(void) { return g_clock_ns; }

static void to_utf16(const char *ascii, uint16_t *out, size_t *out_len) {
    size_t n = strlen(ascii);
    for (size_t i = 0; i < n; i++) out[i] = (uint16_t)(unsigned char)ascii[i];
    out[n] = 0;
    *out_len = n;
}

static const MadeiraProcQosInfo *find_pid(const MadeiraProcQosInfo *list, int n, uint32_t pid) {
    for (int i = 0; i < n; i++) if (list[i].pid == pid) return &list[i];
    return NULL;
}

int main(void) {
    madeira_proc_qos_set_test_clock(test_clock);

    /* 1. Rule parsing: case-insensitive globs, first-match-wins, quotes/spaces. */
    unsetenv("MADEIRA_PROC_AUTO_ECO");
    setenv("MADEIRA_PROCESS_QOS",
           "  \"SteamWebHelper.EXE\" = background ; steam*.exe = utility ; BadRule ; ???.exe = bogus ; *game*.exe = initiated ", 1);
    madeira_proc_qos_reset_session();

    void *peb_cef   = (void *)0x1000;
    void *peb_steam = (void *)0x2000;
    void *peb_game  = (void *)0x3000;
    void *peb_other = (void *)0x4000;

    uint16_t wbuf[256];
    size_t wlen = 0;
    to_utf16("\\??\\C:\\Program Files (x86)\\Steam\\bin\\cef\\SteamWebHelper.exe", wbuf, &wlen);
    madeira_proc_qos_register_utf16(peb_cef, 0x10, wbuf, wlen);
    madeira_proc_qos_register(peb_steam, 0x20, "C:\\Steam\\Steam.exe");
    madeira_proc_qos_register(peb_game,  0x30, "D:\\Games\\MyGame64.exe");
    madeira_proc_qos_register(peb_other, 0x40, "C:\\Windows\\System32\\explorer.exe");

    int mode = 0, is_ov = 0;
    assert(madeira_proc_qos_resolve_for_peb(peb_cef, g_clock_ns, &mode, &is_ov) == QOS_CLASS_BACKGROUND);
    assert(mode == MADEIRA_PROC_QOS_BACKGROUND && is_ov == 0);
    assert(madeira_proc_qos_resolve_for_peb(peb_steam, g_clock_ns, &mode, &is_ov) == QOS_CLASS_UTILITY);
    assert(mode == MADEIRA_PROC_QOS_E_CORE && is_ov == 0);
    assert(madeira_proc_qos_resolve_for_peb(peb_game, g_clock_ns, &mode, &is_ov) == QOS_CLASS_USER_INITIATED);
    assert(mode == MADEIRA_PROC_QOS_INITIATED && is_ov == 0);
    assert(madeira_proc_qos_resolve_for_peb(peb_other, g_clock_ns, &mode, &is_ov) == 0);
    assert(mode == MADEIRA_PROC_QOS_AUTO && is_ov == 0);

    /* 2. Manual override wins over MADEIRA_PROCESS_QOS rules & bumps eco_gen. */
    int gen0 = madeira_proc_qos_get_eco_gen();
    assert(madeira_proc_qos_set_override(0x10, MADEIRA_PROC_QOS_P_CORE) == 1);
    assert(madeira_proc_qos_get_eco_gen() > gen0);
    assert(madeira_proc_qos_resolve_for_peb(peb_cef, g_clock_ns, &mode, &is_ov) == QOS_CLASS_USER_INTERACTIVE);
    assert(mode == MADEIRA_PROC_QOS_P_CORE && is_ov == 1);

    gen0 = madeira_proc_qos_get_eco_gen();
    madeira_proc_qos_clear_overrides();
    assert(madeira_proc_qos_get_eco_gen() > gen0);
    assert(madeira_proc_qos_resolve_for_peb(peb_cef, g_clock_ns, &mode, &is_ov) == QOS_CLASS_BACKGROUND);
    assert(is_ov == 0);

    /* 3. Auto companion E-core + active game detection state machine. */
    unsetenv("MADEIRA_PROCESS_QOS");
    setenv("MADEIRA_PROC_AUTO_ECO", "1", 1);
    madeira_proc_qos_reset_session();
    assert(madeira_proc_qos_get_auto_companion() == 1);

    madeira_proc_qos_thread_enter(peb_steam, 0x20, NULL, 0);
    madeira_proc_qos_register(peb_steam, 0x20, "C:\\Steam\\steam.exe");
    madeira_proc_qos_register(peb_cef,   0x10, "C:\\Steam\\steamwebhelper.exe");
    madeira_proc_qos_register(peb_other, 0x40, "C:\\Windows\\explorer.exe");
    madeira_proc_qos_register(peb_game,  0x30, "D:\\Games\\eldenring.exe");
    madeira_proc_qos_thread_enter(peb_game, 0x30, NULL, 0);
    madeira_proc_qos_thread_enter(peb_game, 0x30, NULL, 0);

    /* Companions must NEVER promote to active game even with many full-res presents. */
    for (int i = 0; i < 12; i++) {
        g_clock_ns += 16000000ULL;
        madeira_proc_qos_note_present_peb(peb_steam, 1280, 720, g_clock_ns);
        madeira_proc_qos_note_present_peb(peb_cef,   1280, 720, g_clock_ns);
    }
    assert(madeira_proc_qos_resolve_for_peb(peb_steam, g_clock_ns, &mode, &is_ov) == 0);
    assert(madeira_proc_qos_resolve_for_peb(peb_cef,   g_clock_ns, &mode, &is_ov) == 0);

    /* Tiny helper windows (<320x200) must NOT promote the game either. */
    for (int i = 0; i < 10; i++) {
        g_clock_ns += 16000000ULL;
        madeira_proc_qos_note_present_peb(peb_game, 128, 128, g_clock_ns);
    }
    assert(madeira_proc_qos_resolve_for_peb(peb_steam, g_clock_ns, &mode, &is_ov) == 0);

    /* Real game presenting >=5 full-res frames promotes and moves companions to E/BG. */
    gen0 = madeira_proc_qos_get_eco_gen();
    for (int i = 0; i < 5; i++) {
        g_clock_ns += 16000000ULL;
        madeira_proc_qos_note_present_peb(peb_game, 1280, 720, g_clock_ns);
    }
    assert(madeira_proc_qos_get_eco_gen() > gen0);
    assert(madeira_proc_qos_resolve_for_peb(peb_game,  g_clock_ns, &mode, &is_ov) == 0);
    assert(madeira_proc_qos_resolve_for_peb(peb_steam, g_clock_ns, &mode, &is_ov) == QOS_CLASS_UTILITY);
    assert(madeira_proc_qos_resolve_for_peb(peb_other, g_clock_ns, &mode, &is_ov) == QOS_CLASS_UTILITY);
    assert(madeira_proc_qos_resolve_for_peb(peb_cef,   g_clock_ns, &mode, &is_ov) == QOS_CLASS_BACKGROUND);

    /* Snapshot list verifies fields, thread counts, active flag, and effective modes. */
    MadeiraProcQosInfo list[16];
    int n = madeira_proc_qos_list(list, 16);
    assert(n == 4);
    const MadeiraProcQosInfo *ig = find_pid(list, n, 0x30);
    const MadeiraProcQosInfo *is = find_pid(list, n, 0x20);
    const MadeiraProcQosInfo *ic = find_pid(list, n, 0x10);
    assert(ig && strcmp(ig->name, "eldenring.exe") == 0 && ig->is_active_game == 1 && ig->thread_count == 2 && ig->effective_mode == MADEIRA_PROC_QOS_P_CORE);
    assert(is && strcmp(is->name, "steam.exe") == 0 && is->is_active_game == 0 && is->is_companion == 1 && is->effective_mode == MADEIRA_PROC_QOS_E_CORE);
    assert(ic && strcmp(ic->name, "steamwebhelper.exe") == 0 && ic->effective_mode == MADEIRA_PROC_QOS_BACKGROUND);

    /* Fast-path present touch via madeira_proc_qos_note_present() (NULL-safe + PEB-aware). */
    madeira_proc_qos_set_test_current_peb(NULL);
    madeira_proc_qos_note_present(1280, 720); /* must not crash */
    madeira_proc_qos_set_test_current_peb(peb_game);
    g_clock_ns += 16000000ULL;
    madeira_proc_qos_note_present(1280, 720);

    /* Live toggle OFF restores companions immediately. */
    gen0 = madeira_proc_qos_get_eco_gen();
    madeira_proc_qos_set_auto_companion(0);
    assert(madeira_proc_qos_get_eco_gen() > gen0);
    assert(madeira_proc_qos_resolve_for_peb(peb_steam, g_clock_ns, &mode, &is_ov) == 0);
    assert(madeira_proc_qos_resolve_for_peb(peb_cef,   g_clock_ns, &mode, &is_ov) == 0);

    /* Live toggle back ON takes effect immediately (active_game stayed tracked). */
    madeira_proc_qos_set_auto_companion(1);
    assert(madeira_proc_qos_resolve_for_peb(peb_steam, g_clock_ns, &mode, &is_ov) == QOS_CLASS_UTILITY);

    /* Idle expiry (>3.5 s without presents) restores companions automatically. */
    g_clock_ns += 4000000000ULL;
    gen0 = madeira_proc_qos_get_eco_gen();
    assert(madeira_proc_qos_resolve_for_peb(peb_steam, g_clock_ns, &mode, &is_ov) == 0);
    assert(madeira_proc_qos_get_eco_gen() > gen0);

    /* Re-promote game, then test immediate cleanup on process exit & PEB reuse. */
    for (int i = 0; i < 5; i++) {
        g_clock_ns += 16000000ULL;
        madeira_proc_qos_note_present_peb(peb_game, 1920, 1080, g_clock_ns);
    }
    assert(madeira_proc_qos_resolve_for_peb(peb_steam, g_clock_ns, &mode, &is_ov) == QOS_CLASS_UTILITY);
    assert(madeira_proc_qos_set_override(0x30, MADEIRA_PROC_QOS_E_CORE) == 1);
    gen0 = madeira_proc_qos_get_eco_gen();
    madeira_proc_qos_unregister(peb_game);
    assert(madeira_proc_qos_get_eco_gen() > gen0);
    assert(madeira_proc_qos_resolve_for_peb(peb_steam, g_clock_ns, &mode, &is_ov) == 0);

    /* Reusing the freed PEB address must NOT inherit the dead override or thread count. */
    madeira_proc_qos_register(peb_game, 0x99, "D:\\Games\\hades.exe");
    assert(madeira_proc_qos_resolve_for_peb(peb_game, g_clock_ns, &mode, &is_ov) == 0);
    assert(is_ov == 0);
    n = madeira_proc_qos_list(list, 16);
    const MadeiraProcQosInfo *ih = find_pid(list, n, 0x99);
    assert(ih && strcmp(ih->name, "hades.exe") == 0 && ih->thread_count == 0 && ih->override_mode == MADEIRA_PROC_QOS_AUTO);

    /* Thread exit clamps cleanly at 0. */
    madeira_proc_qos_thread_exit(peb_game);
    n = madeira_proc_qos_list(list, 16);
    ih = find_pid(list, n, 0x99);
    assert(ih && ih->thread_count == 0);

    /* Session reset clears all slots. */
    madeira_proc_qos_reset_session();
    assert(madeira_proc_qos_list(list, 16) == 0);
    assert(madeira_proc_qos_has_active_game() == 0);

    /* 4. Active-game CEF spawn gate (MADEIRA_CEF_GAME_GATE default 1). */
    unsetenv("MADEIRA_CEF_GAME_GATE");
    unsetenv("MADEIRA_CEF_CRASH_BREAKER");
    setenv("MADEIRA_PROC_AUTO_ECO", "0", 1); /* Game gate must work even when auto-ECO is off */
    madeira_proc_qos_reset_session();

    uint16_t w_cef[256], w_steam[256], w_game[256];
    size_t l_cef = 0, l_steam = 0, l_game = 0;
    to_utf16("\\??\\C:\\Program Files (x86)\\Steam\\bin\\cef\\cef.win64\\SteamWebHelper.exe", w_cef, &l_cef);
    to_utf16("C:\\Program Files (x86)\\Steam\\steam.exe", w_steam, &l_steam);
    to_utf16("D:\\Games\\eldenring.exe", w_game, &l_game);

    madeira_proc_qos_register(peb_game, 0x30, "D:\\Games\\eldenring.exe");
    assert(madeira_proc_qos_has_active_game() == 0);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);

    for (int i = 0; i < 5; i++) {
        g_clock_ns += 16000000ULL;
        madeira_proc_qos_note_present_peb(peb_game, 1280, 720, g_clock_ns);
    }
    assert(madeira_proc_qos_has_active_game() == 1);
    /* Non-crashpad steamwebhelper blocked while active game renders. */
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 1);
    /* Crashpad & other executables are NEVER blocked. */
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 1) == 0);
    assert(madeira_proc_qos_cef_spawn_blocked(w_steam, l_steam, 0) == 0);
    assert(madeira_proc_qos_cef_spawn_blocked(w_game, l_game, 0) == 0);
    assert(madeira_proc_qos_cef_spawn_blocked(NULL, 0, 0) == 0);

    /* MADEIRA_CEF_GAME_GATE=0 disables active-game blocking cleanly on reload. */
    setenv("MADEIRA_CEF_GAME_GATE", "0", 1);
    madeira_proc_qos_reload_rules();
    assert(madeira_proc_qos_has_active_game() == 1);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);

    /* Re-enabling game gate resumes blocking until game exits or expires. */
    unsetenv("MADEIRA_CEF_GAME_GATE");
    madeira_proc_qos_reload_rules();
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 1);

    /* Idle expiry (>3.5 s) clears active game and unblocks steamwebhelper. */
    g_clock_ns += 3600000000ULL;
    assert(madeira_proc_qos_has_active_game() == 0);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);

    /* Re-promote game, then verify game exit immediately unblocks steamwebhelper. */
    for (int i = 0; i < 5; i++) {
        g_clock_ns += 16000000ULL;
        madeira_proc_qos_note_present_peb(peb_game, 1920, 1080, g_clock_ns);
    }
    assert(madeira_proc_qos_has_active_game() == 1);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 1);
    madeira_proc_qos_unregister(peb_game);
    assert(madeira_proc_qos_has_active_game() == 0);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);

    /* 5. Reserve-fail + fatal exit crash breaker (4 GiB & 8 GiB). */
    madeira_proc_qos_reset_session();
    void *peb_cef1 = (void *)0x5000;
    void *peb_cef2 = (void *)0x6000;

    /* Non-qualifying alloc fails must NOT record a reserve failure. */
    madeira_proc_qos_cef_note_alloc_fail(peb_cef1, w_cef, l_cef, 4ULL << 30, 0x3000u, 0xc0000017u); /* COMMIT|RESERVE */
    madeira_proc_qos_cef_note_alloc_fail(peb_cef1, w_cef, l_cef, 4ULL << 30, 0x2000u, 0xc0000018u); /* wrong status */
    madeira_proc_qos_cef_note_alloc_fail(peb_cef1, w_cef, l_cef, 2ULL << 30, 0x2000u, 0xc0000017u); /* < 4 GiB */
    madeira_proc_qos_cef_note_alloc_fail(peb_cef1, w_cef, l_cef, 64ULL << 30, 0x2000u, 0xc0000017u); /* > 32 GiB */
    madeira_proc_qos_cef_note_alloc_fail(peb_cef1, w_steam, l_steam, 8ULL << 30, 0x2000u, 0xc0000017u); /* other exe */
    g_clock_ns += 1000000000ULL;
    madeira_proc_qos_cef_note_exit(peb_cef1, w_cef, l_cef, 0x80000003u); /* 1st crash alone -> no trip */
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);

    /* Qualifying 4 GiB reserve fail + clean exit 0 clears peb without tripping. */
    madeira_proc_qos_reset_session();
    madeira_proc_qos_cef_note_alloc_fail(peb_cef1, w_cef, l_cef, 4ULL << 30, 0x2000u, 0xc0000017u);
    madeira_proc_qos_cef_note_exit(peb_cef1, w_cef, l_cef, 0u);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);
    /* Reused PEB exiting abnormally later must NOT inherit cleared reserve-fail record. */
    g_clock_ns += 1000000000ULL;
    madeira_proc_qos_cef_note_exit(peb_cef1, w_cef, l_cef, 0x80000003u);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);

    /* 4 GiB reserve fail + 0x80000003 trips session breaker immediately,
     * even if QoS resolution or present hooks ran on that PEB before exit. */
    madeira_proc_qos_reset_session();
    madeira_proc_qos_register_utf16(peb_cef1, 0x50, w_cef, l_cef);
    madeira_proc_qos_cef_note_alloc_fail(peb_cef1, w_cef, l_cef, 4ULL << 30, 0x2000u, 0xc0000017u);
    (void)madeira_proc_qos_resolve_for_peb(peb_cef1, g_clock_ns, &mode, &is_ov);
    madeira_proc_qos_note_present_peb(peb_cef1, 1280, 720, g_clock_ns);
    madeira_proc_qos_cef_note_exit(peb_cef1, w_cef, l_cef, 0x80000003u);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 1);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 1) == 0); /* crashpad still allowed */
    assert(madeira_proc_qos_cef_spawn_blocked(w_steam, l_steam, 0) == 0); /* other exes unaffected */

    /* 8 GiB reserve fail (MEM_RESERVE|MEM_TOP_DOWN) + 0x80000003 trips permanent session breaker
     * (stays blocked even after >60 s; only reset_session clears it). */
    madeira_proc_qos_reset_session();
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);
    madeira_proc_qos_cef_note_alloc_fail(peb_cef2, w_cef, l_cef, 8ULL << 30, 0x102000u, 0xc0000017u);
    madeira_proc_qos_cef_note_exit(peb_cef2, w_cef, l_cef, 0x80000003u);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 1);
    g_clock_ns += 120000000000ULL; /* >60 s later: permanent OOM breaker must NOT auto-expire */
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 1);

    /* Also verify 0xc0000017, 0xc0000409, 0xc0000005 trip breaker after reserve fail. */
    const unsigned int fatal_codes[3] = { 0xc0000017u, 0xc0000409u, 0xc0000005u };
    for (int k = 0; k < 3; k++) {
        madeira_proc_qos_reset_session();
        madeira_proc_qos_cef_note_alloc_fail(peb_cef1, w_cef, l_cef, 16ULL << 30, 0x2000u, 0xc0000017u);
        madeira_proc_qos_cef_note_exit(peb_cef1, w_cef, l_cef, fatal_codes[k]);
        assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 1);
    }

    /* 6. Non-OOM rolling 60 s crash window: >=5 distinct-PEB nonzero exits within 60 s trips a
     *    60 s cooldown (2, 3, or 4 crashes do NOT block Steam startup); duplicate
     *    NtTerminateProcess(0) + NtTerminateProcess(-1) on the SAME dying PEB counts as 1 crash. */
    madeira_proc_qos_reset_session();
    g_clock_ns = 10000000000ULL;
    void *peb_batch[6] = {
        (void *)0x5100, (void *)0x5200, (void *)0x5300,
        (void *)0x5400, (void *)0x5500, (void *)0x5600
    };
    /* 4 distinct PEBs, EACH calling NtTerminateProcess(0) + NtTerminateProcess(-1), still do NOT trip! */
    for (int i = 0; i < 4; i++) {
        g_clock_ns += 5000000000ULL;
        madeira_proc_qos_register_utf16(peb_batch[i], (uint32_t)(0x51 + i), w_cef, l_cef);
        madeira_proc_qos_cef_note_exit(peb_batch[i], w_cef, l_cef, 0xc0000005u);
        madeira_proc_qos_unregister(peb_batch[i]);
        g_clock_ns += 1000000ULL; /* 1 ms later: RtlExitUserProcess second NtTerminateProcess call */
        madeira_proc_qos_cef_note_exit(peb_batch[i], w_cef, l_cef, 0xc0000005u);
        madeira_proc_qos_unregister(peb_batch[i]);
        assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);
    }

    /* Non-steamwebhelper abnormal exit does NOT count toward CEF crash window. */
    g_clock_ns += 1000000000ULL;
    madeira_proc_qos_cef_note_exit(peb_steam, w_steam, l_steam, 0xc0000005u);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);

    /* 5th distinct-PEB crash within 60 s DOES trip 60 s cooldown (crashpad/other exes still allowed). */
    g_clock_ns += 5000000000ULL;
    madeira_proc_qos_register_utf16(peb_batch[4], 0x55, w_cef, l_cef);
    madeira_proc_qos_cef_note_exit(peb_batch[4], w_cef, l_cef, 1u);
    madeira_proc_qos_unregister(peb_batch[4]);
    g_clock_ns += 1000000ULL; /* duplicate terminate on 5th PEB must stay cleanly deduped */
    madeira_proc_qos_cef_note_exit(peb_batch[4], w_cef, l_cef, 1u);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 1);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 1) == 0);
    assert(madeira_proc_qos_cef_spawn_blocked(w_steam, l_steam, 0) == 0);

    /* Still blocked at +59 s inside cooldown. */
    g_clock_ns += 59000000000ULL - 2000000ULL;
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 1);

    /* Advancing past 60 s cooldown automatically clears cooldown and unblocks retry. */
    g_clock_ns += 2000000000ULL;
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);

    /* A single crash after cooldown expiry starts a fresh window and must NOT immediately re-trip. */
    g_clock_ns += 1000000000ULL;
    madeira_proc_qos_cef_note_exit(peb_batch[5], w_cef, l_cef, 0xc0000005u);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);

    /* Reused PEB (re-registered) counts normally, and crashes >60 s old drop out of the rolling window. */
    madeira_proc_qos_reset_session();
    g_clock_ns = 100000000000ULL;
    /* 4 crashes at t+0, t+10, t+20, t+30 -> not tripped; 5th at t+65 expires t+0 -> still only 4 in window! */
    for (int i = 0; i < 4; i++) {
        madeira_proc_qos_register_utf16(peb_cef1, (uint32_t)(0x60 + i), w_cef, l_cef);
        madeira_proc_qos_cef_note_exit(peb_cef1, w_cef, l_cef, 1u);
        madeira_proc_qos_unregister(peb_cef1);
        g_clock_ns += 10000000000ULL;
    }
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);
    g_clock_ns = 100000000000ULL + 65000000000ULL; /* t+65: t+0 expired -> window has {10,20,30,65} = 4 */
    madeira_proc_qos_register_utf16(peb_cef1, 0x64, w_cef, l_cef);
    madeira_proc_qos_cef_note_exit(peb_cef1, w_cef, l_cef, 1u);
    madeira_proc_qos_unregister(peb_cef1);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);
    g_clock_ns += 4000000000ULL; /* t+69: window has {10,20,30,65,69} = 5 within 59 s -> trips! */
    madeira_proc_qos_register_utf16(peb_cef1, 0x65, w_cef, l_cef);
    madeira_proc_qos_cef_note_exit(peb_cef1, w_cef, l_cef, 0x80000003u);
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 1);

    /* MADEIRA_CEF_CRASH_BREAKER=0 disables both cooldown and OOM breaker cleanly. */
    setenv("MADEIRA_CEF_CRASH_BREAKER", "0", 1);
    madeira_proc_qos_reload_rules();
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);

    madeira_proc_qos_reset_session();
    madeira_proc_qos_cef_note_alloc_fail(peb_cef1, w_cef, l_cef, 8ULL << 30, 0x2000u, 0xc0000017u);
    madeira_proc_qos_cef_note_exit(peb_cef1, w_cef, l_cef, 0x80000003u);
    for (int i = 0; i < 6; i++) {
        g_clock_ns += 1000000000ULL;
        madeira_proc_qos_cef_note_exit(peb_batch[i], w_cef, l_cef, 0xc0000005u);
    }
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);

    /* reset_session with env unset clears breaker and restores defaults cleanly. */
    unsetenv("MADEIRA_CEF_CRASH_BREAKER");
    unsetenv("MADEIRA_CEF_GAME_GATE");
    unsetenv("MADEIRA_CEF_RETIRE_ON_GAME");
    madeira_proc_qos_reset_session();
    assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);

    /* 7. Retire Win64 steamwebhelper.exe on game launch (Build 114). */
    {
        uint16_t w_sysinfo[128], w_vcredist[128], w_wce[128];
        size_t l_sysinfo = 0, l_vcredist = 0, l_wce = 0;
        to_utf16("C:\\Program Files\\Steam Client\\steamsysinfo.exe", w_sysinfo, &l_sysinfo);
        to_utf16("C:\\Games\\vcredist_x64.exe", w_vcredist, &l_vcredist);
        to_utf16("C:\\Program Files (x86)\\Steam\\steamapps\\common\\Worst Class Ever\\Worst Class Ever.exe", w_wce, &l_wce);

        void *wh_out[4] = {0};
        int armed = 0;
        madeira_proc_qos_register(peb_steam, 0x20, "C:\\Program Files\\Steam Client\\steam.exe");
        madeira_proc_qos_register_utf16(peb_cef1, 0x50, w_cef, l_cef);

        /* Without Win64 CEF VA footprint (e.g. 32-bit Steam), never retire. */
        assert(madeira_proc_qos_cef_retire_for_game(w_wce, l_wce, 0, wh_out, 4, &armed) == 0);
        assert(armed == 0);
        assert(madeira_proc_qos_cef_is_retired_for_game() == 0);
        assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);

        /* Steam utilities and redistributables must NOT trigger retirement. */
        assert(madeira_proc_qos_cef_retire_for_game(w_sysinfo, l_sysinfo, 1, wh_out, 4, &armed) == 0);
        assert(armed == 0);
        assert(madeira_proc_qos_cef_retire_for_game(w_vcredist, l_vcredist, 1, wh_out, 4, &armed) == 0);
        assert(armed == 0);
        assert(madeira_proc_qos_cef_retire_for_game(w_cef, l_cef, 1, wh_out, 4, &armed) == 0);
        assert(armed == 0);

        /* MADEIRA_CEF_RETIRE_ON_GAME=0 disables retirement cleanly. */
        setenv("MADEIRA_CEF_RETIRE_ON_GAME", "0", 1);
        madeira_proc_qos_reload_rules();
        assert(madeira_proc_qos_cef_retire_for_game(w_wce, l_wce, 1, wh_out, 4, &armed) == 0);
        assert(armed == 0);
        unsetenv("MADEIRA_CEF_RETIRE_ON_GAME");
        madeira_proc_qos_reload_rules();

        /* Real game spawn with Win64 CEF VA retires live webhelper and blocks respawns before first frame. */
        assert(madeira_proc_qos_cef_retire_for_game(w_wce, l_wce, 1, wh_out, 4, &armed) == 1);
        assert(armed == 1 && wh_out[0] == peb_cef1);
        assert(madeira_proc_qos_cef_is_retired_for_game() == 1);
        assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 1);
        assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 1) == 0); /* crashpad still allowed */

        /* Registering the game and then unregistering it clears the retirement gate. */
        madeira_proc_qos_unregister(peb_cef1);
        assert(madeira_proc_qos_cef_is_retired_for_game() == 1);
        madeira_proc_qos_register_utf16(peb_game, 0x70, w_wce, l_wce);
        assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 1);
        madeira_proc_qos_unregister(peb_game);
        assert(madeira_proc_qos_cef_is_retired_for_game() == 0);
        assert(madeira_proc_qos_cef_spawn_blocked(w_cef, l_cef, 0) == 0);
    }

    printf("PASS: proc_qos_ios rules, priority, auto-companion, expiry, exit/reuse, snapshot, CEF game-gate, retire-on-game & crash-breaker\n");
    return 0;
}
'''

EXPECTED_SYMBOLS = [
    "madeira_proc_qos_register",
    "madeira_proc_qos_register_utf16",
    "madeira_proc_qos_unregister",
    "madeira_proc_qos_thread_enter",
    "madeira_proc_qos_thread_exit",
    "madeira_proc_qos_note_present",
    "madeira_proc_qos_resolve_for_peb",
    "madeira_proc_qos_list",
    "madeira_proc_qos_set_override",
    "madeira_proc_qos_clear_overrides",
    "madeira_proc_qos_set_auto_companion",
    "madeira_proc_qos_get_auto_companion",
    "madeira_proc_qos_reload_rules",
    "madeira_proc_qos_reset_session",
    "madeira_proc_qos_has_active_game",
    "madeira_proc_qos_cef_note_alloc_fail",
    "madeira_proc_qos_cef_note_exit",
    "madeira_proc_qos_cef_spawn_blocked",
    "madeira_proc_qos_cef_retire_for_game",
    "madeira_proc_qos_cef_is_retired_for_game",
    "madeira_guest_qos_self",
]

REQUIRED_KEYS = [
    "Background processes on efficiency cores",
    "Keeps the active game on performance cores and moves Steam, browser helpers and background services to efficiency cores.",
    "Process core rules (optional)",
    "Process core scheduler",
    "Eco mode is on: all guest threads currently run on efficiency cores.",
    "No Windows processes running yet.",
    "Rendering",
    "Core cluster",
    "Auto",
    "P-core",
    "E-core",
    "BG",
    "Background",
    "Running Windows processes",
    "iOS schedules threads onto performance (P) or efficiency (E) core clusters via QoS rather than fixed core numbers. Changes apply live.",
]
LANGS = ("de", "es", "ko", "pt-BR", "ru", "zh-Hans")


def run(*args):
    print("+", *map(str, args), flush=True)
    return subprocess.run(list(map(str, args)), env=ENV, check=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--skip-lib", action="store_true",
                        help="Skip checking app/Madeira/libntdll_unix.a exports (use before archive rebuild)")
    args = parser.parse_args()

    with tempfile.TemporaryDirectory(prefix="madeira-proc-qos-") as tmp:
        tmp = Path(tmp)
        harness = tmp / "harness.c"
        harness.write_text(TEST_HARNESS, encoding="utf-8")
        # 1. iOS arm64 strict compile check (with -fvisibility=hidden, matching build.sh) + export check
        obj = tmp / "proc_qos_ios.o"
        run("xcrun", "-sdk", "iphoneos", "clang", "-arch", "arm64",
            "-miphoneos-version-min=17.0", "-fvisibility=hidden",
            "-Wall", "-Wextra", "-Werror", "-c", SRC, "-o", obj)
        obj_syms = subprocess.check_output(["xcrun", "nm", "-gU", str(obj)], env=ENV, text=True)
        for sym in EXPECTED_SYMBOLS:
            if sym == "madeira_guest_qos_self":
                continue
            assert f" _{sym}\n" in obj_syms or obj_syms.endswith(f" _{sym}"), f"missing PQ_EXPORT symbol _{sym} in {obj}"
        print(f"PASS: proc_qos_ios.o (iOS arm64, -fvisibility=hidden) exports all {len(EXPECTED_SYMBOLS) - 1} proc-qos symbols")
        # 2. Native macOS unit test execution (ASan + UBSan)
        exe = tmp / "test_proc_qos"
        run("xcrun", "-sdk", "macosx", "clang", "-Wall", "-Wextra", "-Werror",
            "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
            "-DPROC_QOS_HOST_TEST", f"-I{ROOT / 'build/ntdll-unix'}",
            SRC, harness, "-o", exe)
        run(exe)

    # 3. Verify libntdll_unix.a exports
    if not args.skip_lib:
        syms = subprocess.check_output(["xcrun", "nm", "-gU", str(LIB)], env=ENV, text=True)
        for sym in EXPECTED_SYMBOLS:
            assert f" _{sym}\n" in syms or syms.endswith(f" _{sym}"), f"missing symbol _{sym} in {LIB}"
        print(f"PASS: libntdll_unix.a exports all {len(EXPECTED_SYMBOLS)} proc-qos symbols")
    else:
        print("SKIP: libntdll_unix.a export check (--skip-lib)")

    # 4. Verify static wiring in process_ios.c and thread_ios.c
    proc_src = (ROOT / "build/ntdll-unix/process_ios.c").read_text(encoding="utf-8")
    thread_src = (ROOT / "build/ntdll-unix/thread_ios.c").read_text(encoding="utf-8")
    assert "madeira_proc_qos_cef_spawn_blocked(" in proc_src
    assert proc_src.index("ios_steam_cef_spawn_blocked(getenv(") < proc_src.index("if (qos_cef_blocked < 0)")
    assert proc_src.index("if (qos_cef_blocked < 0)") < proc_src.index("if (!(startup_info = create_startup_info(")
    assert proc_src.index("madeira_proc_qos_cef_note_exit(") < proc_src.index("madeira_proc_qos_unregister( teb->Peb )")
    assert "tq_self_tid = (unsigned)(ULONG_PTR)" in thread_src
    print("PASS: process_ios.c & thread_ios.c CEF-gate and tid wiring verified")

    # 5. Verify 6-language localizations
    xcstrings = json.loads(STRINGS.read_text(encoding="utf-8"))["strings"]
    for key in REQUIRED_KEYS:
        assert key in xcstrings, f"missing localization key: {key}"
        locs = xcstrings[key].get("localizations", {})
        for lang in LANGS:
            val = locs.get(lang, {}).get("stringUnit", {}).get("value", "")
            assert val.strip(), f"missing {lang} translation for: {key}"
    print(f"PASS: Localizable.xcstrings translates all {len(REQUIRED_KEYS)} process-scheduler keys into 6 languages")


if __name__ == "__main__":
    main()
