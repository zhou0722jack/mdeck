#!/usr/bin/env python3
"""Offline regression suite for Build 153 Steam background-client virtual memory priority.

Verifies:
  Group A (ASan + UBSan over real build/ntdll-unix/memory_policy_ios.c):
    - Strict canonical path classification (UTF-8 & UTF-16) for steam.exe,
      steamservice.exe (client & Common Files), steamwebhelper.exe, and
      canonical Steam aux helpers; rejects steamapps games (cs2.exe, fake
      steam.exe), prefix collisions, Madeira Dock, traversal, relative paths,
      trailing dots/spaces, NTFS ADS, and non-ASCII homoglyphs.
    - Per-PEB registration, ABA PEB VA reuse, unregistration, session reset/clear,
      steam-launcher-swap = 0 rollback, steam-launcher-swap-min-mb clamping (1..64),
      cap-guard / disk-guard / donor-only / no-file / 32-bit WoW32 guards, and
      rate-limited redacted [steam-swap] diagnostics.

  Group B (ASan + UBSan over real production virtual_ios.c swap-tier core with -DWINE_IOS
           linked against memory_policy_ios.c, real mmap + sparse file + simulated Donor pool):
    - Hit from t=0 (steam.exe, steamservice.exe, steamwebhelper.exe, aux) -> swap file.
    - Explicit swap-x64 = 1 overridden ONLY for background Steam roles; child cs2.exe
      does NOT inherit Steam role and keeps Donor RAM first + global 8 MB threshold.
    - Disabled (steam-launcher-swap = 0) & wrong route (INACTIVE) preserve original behavior.
    - memory-auto = 1 preservation alongside Steam launcher swap.
    - 32-bit WoW64 safety boundary preserved (wow=1 stays Donor-RAM-only under swap-wow64=0).
    - steamwebhelper.exe browser file_only rule preserved (never steals Donor RAM when file full).
    - Protected views (EXEC/GUARD/WRITECOPY/WRITEWATCH/RO, SEC_IMAGE/SEC_FILE/SEC_RESERVE/
      SYSTEM/PLACEHOLDER/ARM64EC, TEB/THREAD_STACK/JIT_ALIASED/WOW_CPU/QUARANTINED/DEAD_ADVISED,
      FEX/JIT overlap, foreign/mismatched view owner, already-backed active extents) untouched.
    - Safe fallbacks on disk-guard, cap-guard, file-full, donor-only, no-file, mmap failure.
    - Session reset / reentry / ABA PEB reuse and multi-cycle alloc/write/read/release
      (real F_PUNCHHOLE) data-integrity verification.

  Group C (Production Swift compilation & execution):
    - SteamClient.launcherSwapSession(for:) typed routing matrix (no CLI-string guessing).
    - Build 152 -> 153 incremental migration, BOM/CRLF/comment/opt-out preservation,
      idempotency, downgrade/re-upgrade, rollback to 0.
    - Source wiring verification across ContentView, Library, WineProcessBridge, loader/server/process.
"""
from __future__ import annotations

import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]


def run_cmd(cmd, *, cwd=None, env=None, capture=True):
    r = subprocess.run(
        cmd,
        cwd=cwd,
        env=env,
        capture_output=capture,
        text=True,
    )
    if r.returncode != 0:
        sys.stderr.write(f"COMMAND FAILED ({r.returncode}): {' '.join(map(str, cmd))}\n")
        if r.stdout:
            sys.stderr.write(r.stdout + "\n")
        if r.stderr:
            sys.stderr.write(r.stderr + "\n")
        raise AssertionError(f"Command failed: {cmd[0]}")
    return r


def test_group_a_policy():
    print("=== Group A: Real memory_policy_ios.c classifier, PEB lifecycle & guards (ASan/UBSan) ===")
    c_src = r'''
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
#include "build/madeira_mem_policy.h"

uint64_t madeira_mem_test_proc_avail(void) { return 2400ull << 20; }
void madeira_memory_notify_wake_server(void) {}

static void to_utf16(const char *s, uint16_t *out, size_t *out_len) {
    size_t n = strlen(s);
    for (size_t i = 0; i < n; i++) out[i] = (unsigned char)s[i];
    *out_len = n;
}

static void write_cfg(const char *dir, const char *body) {
    char path[512];
    snprintf(path, sizeof(path), "%s/madeira.cfg", dir);
    FILE *f = fopen(path, "w");
    assert(f != NULL);
    fputs(body, f);
    fclose(f);
    setenv("MADEIRA_DOCS_DIR", dir, 1);
    madeira_mem_policy_reload_config();
}

int main(int argc, char **argv) {
    assert(argc == 2);
    const char *tmpdir = argv[1];
    const char *dir64 = "C:\\Program Files\\Steam Client";
    const char *dir32 = "C:\\Program Files\\Steam Client32";

    /* 1. Canonical path classifier (UTF-8 and UTF-16). */
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\steam.exe") == MADEIRA_STEAM_ROLE_MAIN);
    assert(madeira_steam_classify_image_utf8(dir64, "\\??\\C:\\Program Files\\Steam Client\\STEAM.EXE") == MADEIRA_STEAM_ROLE_MAIN);
    assert(madeira_steam_classify_image_utf8(dir64, "c:/program files/steam client/steam.exe") == MADEIRA_STEAM_ROLE_MAIN);
    assert(madeira_steam_classify_image_utf8(dir32, "C:\\Program Files\\Steam Client32\\steam.exe") == MADEIRA_STEAM_ROLE_MAIN);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client32\\steam.exe") == MADEIRA_STEAM_ROLE_NONE);

    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\bin\\steamservice.exe") == MADEIRA_STEAM_ROLE_SERVICE);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\steamservice.exe") == MADEIRA_STEAM_ROLE_SERVICE);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files (x86)\\Common Files\\Steam\\steamservice.exe") == MADEIRA_STEAM_ROLE_SERVICE);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Common Files\\Steam\\steamservice.exe") == MADEIRA_STEAM_ROLE_SERVICE);

    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\bin\\cef\\cef.win64\\steamwebhelper.exe") == MADEIRA_STEAM_ROLE_WEBHELPER);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\bin\\cef\\cef.win7x64\\steamwebhelper.exe") == MADEIRA_STEAM_ROLE_WEBHELPER);

    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\steamerrorreporter64.exe") == MADEIRA_STEAM_ROLE_AUX);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\gameoverlayui64.exe") == MADEIRA_STEAM_ROLE_AUX);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\bin\\steam_monitor.exe") == MADEIRA_STEAM_ROLE_AUX);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\bin\\fossilize-replay64.exe") == MADEIRA_STEAM_ROLE_AUX);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\bin\\hardwareupdater\\hardwareupdater.exe") == MADEIRA_STEAM_ROLE_AUX);

    /* Rejections: games, spoofs, prefix collisions, Dock, relative, traversal, ADS, homoglyphs. */
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\steamapps\\common\\Counter-Strike Global Offensive\\game\\bin\\win64\\cs2.exe") == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\steamapps\\common\\Spoof\\steam.exe") == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client2\\steam.exe") == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files (x86)\\Steam\\steam.exe") == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Games\\steam.exe") == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_steam_classify_image_utf8(dir64, "steam.exe") == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\..\\Steam Client\\steam.exe") == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\.\\steam.exe") == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\steam.exe.") == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\steam.exe ") == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\steam.exe:ads") == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\bin\\x64launcher.exe") == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_steam_classify_image_utf8(dir64, "C:\\Program Files\\Steam Client\\streaming_client.exe") == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_steam_classify_image_utf8(dir64, "\\\\server\\share\\steam.exe") == MADEIRA_STEAM_ROLE_NONE);
    {
        /* Non-ASCII homoglyph rejection in UTF-16 */
        uint16_t homoglyph[64];
        size_t len = 0;
        to_utf16("C:\\Program Files\\Steam Client\\steam.exe", homoglyph, &len);
        assert(madeira_steam_classify_image_utf16(dir64, homoglyph, len) == MADEIRA_STEAM_ROLE_MAIN);
        homoglyph[len - 6] = 0x0430; /* Cyrillic small letter a */
        assert(madeira_steam_classify_image_utf16(dir64, homoglyph, len) == MADEIRA_STEAM_ROLE_NONE);
    }

    /* 2. Config normalization & clamping. */
    {
        struct madeira_mem_policy_config c;
        memset(&c, 0, sizeof(c));
        c.steam_launcher_swap = -1;
        c.steam_launcher_swap_min_mb = 0;
        madeira_mem_config_normalize(&c);
        assert(c.steam_launcher_swap == 1);
        assert(c.steam_launcher_swap_min_mb == 1);

        c.steam_launcher_swap = 0;
        c.steam_launcher_swap_min_mb = 999;
        madeira_mem_config_normalize(&c);
        assert(c.steam_launcher_swap == 0);
        assert(c.steam_launcher_swap_min_mb == 64);

        c.steam_launcher_swap_min_mb = -5;
        madeira_mem_config_normalize(&c);
        assert(c.steam_launcher_swap_min_mb == 1);
    }

    /* 3. Pure engine guard decisions. */
    {
        struct madeira_mem_policy_config cfg;
        int reason = 0;
        memset(&cfg, 0, sizeof(cfg));
        cfg.steam_launcher_swap = 1;
        cfg.steam_launcher_swap_min_mb = 2;
        madeira_mem_config_normalize(&cfg);

        /* Normal valid allow */
        assert(madeira_mem_engine_steam_launcher_try_file_first(
            &cfg, MADEIRA_STEAM_ROUTE_LIBRARY_CLIENT, MADEIRA_STEAM_ROLE_MAIN, 0,
            1, 0, 2ull << 20, 100ull << 20, 4096ull << 20, 8192ull << 20, 1, &reason) == 1);
        assert(reason == MADEIRA_STEAM_SWAP_REASON_FILE_FIRST);

        /* Below Steam private min */
        assert(madeira_mem_engine_steam_launcher_try_file_first(
            &cfg, MADEIRA_STEAM_ROUTE_LIBRARY_CLIENT, MADEIRA_STEAM_ROLE_MAIN, 0,
            1, 0, 1ull << 20, 100ull << 20, 4096ull << 20, 8192ull << 20, 1, &reason) == 0);
        assert(reason == MADEIRA_STEAM_SWAP_REASON_BELOW_MIN);

        /* Disabled */
        cfg.steam_launcher_swap = 0;
        assert(madeira_mem_engine_steam_launcher_try_file_first(
            &cfg, MADEIRA_STEAM_ROUTE_LIBRARY_CLIENT, MADEIRA_STEAM_ROLE_MAIN, 0,
            1, 0, 4ull << 20, 100ull << 20, 4096ull << 20, 8192ull << 20, 1, &reason) == 0);
        assert(reason == MADEIRA_STEAM_SWAP_REASON_DISABLED);
        cfg.steam_launcher_swap = 1;

        /* Wrong route */
        assert(madeira_mem_engine_steam_launcher_try_file_first(
            &cfg, MADEIRA_STEAM_ROUTE_INACTIVE, MADEIRA_STEAM_ROLE_MAIN, 0,
            1, 0, 4ull << 20, 100ull << 20, 4096ull << 20, 8192ull << 20, 1, &reason) == 0);
        assert(reason == MADEIRA_STEAM_SWAP_REASON_WRONG_ROUTE);

        /* Non-Steam role */
        assert(madeira_mem_engine_steam_launcher_try_file_first(
            &cfg, MADEIRA_STEAM_ROUTE_LIBRARY_CLIENT, MADEIRA_STEAM_ROLE_NONE, 0,
            1, 0, 4ull << 20, 100ull << 20, 4096ull << 20, 8192ull << 20, 1, &reason) == 0);
        assert(reason == MADEIRA_STEAM_SWAP_REASON_NOT_STEAM_ROLE);

        /* 32-bit WoW32 safety boundary */
        assert(madeira_mem_engine_steam_launcher_try_file_first(
            &cfg, MADEIRA_STEAM_ROUTE_LIBRARY_CLIENT, MADEIRA_STEAM_ROLE_MAIN, 1,
            1, 0, 4ull << 20, 100ull << 20, 4096ull << 20, 8192ull << 20, 1, &reason) == 0);
        assert(reason == MADEIRA_STEAM_SWAP_REASON_WOW32);

        /* Donor-only mode */
        assert(madeira_mem_engine_steam_launcher_try_file_first(
            &cfg, MADEIRA_STEAM_ROUTE_LIBRARY_CLIENT, MADEIRA_STEAM_ROLE_MAIN, 0,
            0, 1, 4ull << 20, 0, 0, 8192ull << 20, 1, &reason) == 0);
        assert(reason == MADEIRA_STEAM_SWAP_REASON_DONOR_ONLY);

        /* No swap file */
        assert(madeira_mem_engine_steam_launcher_try_file_first(
            &cfg, MADEIRA_STEAM_ROUTE_LIBRARY_CLIENT, MADEIRA_STEAM_ROLE_MAIN, 0,
            0, 0, 4ull << 20, 0, 0, 8192ull << 20, 1, &reason) == 0);
        assert(reason == MADEIRA_STEAM_SWAP_REASON_NO_FILE);

        /* Cap guard (4096 MB cap -> 256 MB margin -> max 3840 MB) */
        assert(madeira_mem_engine_steam_launcher_try_file_first(
            &cfg, MADEIRA_STEAM_ROUTE_LIBRARY_CLIENT, MADEIRA_STEAM_ROLE_MAIN, 0,
            1, 0, 16ull << 20, 3830ull << 20, 4096ull << 20, 8192ull << 20, 1, &reason) == 0);
        assert(reason == MADEIRA_STEAM_SWAP_REASON_CAP_GUARD);

        /* Disk guard (< 1 GiB free or invalid statvfs) */
        assert(madeira_mem_engine_steam_launcher_try_file_first(
            &cfg, MADEIRA_STEAM_ROUTE_LIBRARY_CLIENT, MADEIRA_STEAM_ROLE_MAIN, 0,
            1, 0, 16ull << 20, 100ull << 20, 4096ull << 20, 900ull << 20, 1, &reason) == 0);
        assert(reason == MADEIRA_STEAM_SWAP_REASON_DISK_GUARD);
        assert(madeira_mem_engine_steam_launcher_try_file_first(
            &cfg, MADEIRA_STEAM_ROUTE_LIBRARY_CLIENT, MADEIRA_STEAM_ROLE_MAIN, 0,
            1, 0, 16ull << 20, 100ull << 20, 4096ull << 20, 8192ull << 20, 0, &reason) == 0);
        assert(reason == MADEIRA_STEAM_SWAP_REASON_DISK_GUARD);
    }

    /* 4. Runtime PEB registry, ABA reuse, config reload, and session reset/clear. */
    write_cfg(tmpdir, "steam-launcher-swap = 1\nsteam-launcher-swap-min-mb = 4\n");
    madeira_mem_policy_session_reset();
    assert(madeira_mem_policy_steam_launcher_min_bytes() == (4ull << 20));
    assert(madeira_mem_policy_steam_launcher_swap_active() == 0); /* route not set */

    madeira_mem_policy_set_steam_launcher_session(1, 730, dir64);
    assert(madeira_mem_policy_steam_launcher_swap_active() == 0); /* no Steam proc registered yet */

    uint16_t u16[256];
    size_t ulen = 0;
    void *peb_steam = (void *)0x11110000ULL;
    void *peb_cs2   = (void *)0x22220000ULL;

    to_utf16("C:\\Program Files\\Steam Client\\steam.exe", u16, &ulen);
    assert(madeira_mem_policy_register_process_utf16(peb_steam, 10, u16, ulen) == MADEIRA_STEAM_ROLE_MAIN);
    assert(madeira_mem_policy_steam_launcher_swap_active() == 1);
    assert(madeira_mem_policy_lookup_steam_proc(peb_steam, 10) == MADEIRA_STEAM_ROLE_MAIN);
    assert(madeira_mem_policy_lookup_steam_proc(peb_steam, 11) == MADEIRA_STEAM_ROLE_NONE); /* wrong gen (ABA) */

    /* Child cs2.exe must NOT match */
    to_utf16("C:\\Program Files\\Steam Client\\steamapps\\common\\Counter-Strike Global Offensive\\game\\bin\\win64\\cs2.exe", u16, &ulen);
    assert(madeira_mem_policy_register_process_utf16(peb_cs2, 20, u16, ulen) == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_mem_policy_lookup_steam_proc(peb_cs2, 20) == MADEIRA_STEAM_ROLE_NONE);

    /* ABA PEB VA reuse: cs2.exe reuses peb_steam with new gen -> must evict old steam slot! */
    assert(madeira_mem_policy_register_process_utf16(peb_steam, 21, u16, ulen) == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_mem_policy_lookup_steam_proc(peb_steam, 10) == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_mem_policy_lookup_steam_proc(peb_steam, 21) == MADEIRA_STEAM_ROLE_NONE);
    assert(madeira_mem_policy_steam_launcher_swap_active() == 0);

    /* Re-register steam.exe, verify rollback via steam-launcher-swap = 0 */
    to_utf16("C:\\Program Files\\Steam Client\\steam.exe", u16, &ulen);
    assert(madeira_mem_policy_register_process_utf16(peb_steam, 22, u16, ulen) == MADEIRA_STEAM_ROLE_MAIN);
    assert(madeira_mem_policy_steam_launcher_swap_active() == 1);
    write_cfg(tmpdir, "steam-launcher-swap = 0\n");
    assert(madeira_mem_policy_steam_launcher_swap_active() == 0);
    assert(madeira_mem_policy_lookup_steam_proc(peb_steam, 22) == MADEIRA_STEAM_ROLE_NONE);

    /* Re-enable, record outcome, clear session and verify clean reset */
    write_cfg(tmpdir, "steam-launcher-swap = 1\n");
    assert(madeira_mem_policy_steam_launcher_swap_active() == 1);
    madeira_mem_policy_steam_launcher_note_outcome(MADEIRA_STEAM_ROLE_MAIN, MADEIRA_STEAM_SWAP_OUTCOME_FILE,
                                                   MADEIRA_STEAM_SWAP_REASON_FILE_FIRST, 2ull << 20);
    struct madeira_steam_swap_snapshot snap;
    madeira_mem_policy_steam_launcher_snapshot(&snap);
    assert(snap.route == MADEIRA_STEAM_ROUTE_LIBRARY_CLIENT);
    assert(snap.app_id == 730);
    assert(snap.file_mapped_bytes == (2ull << 20));
    assert(snap.role_file_mapped_bytes[MADEIRA_STEAM_ROLE_MAIN] == (2ull << 20));

    madeira_mem_policy_clear_steam_launcher_session();
    madeira_mem_policy_steam_launcher_snapshot(&snap);
    assert(snap.route == MADEIRA_STEAM_ROUTE_INACTIVE);
    assert(snap.active_proc_count == 0);
    assert(snap.file_mapped_bytes == 0);

    printf("PASS: Group A classifier, PEB ABA lifecycle, clamping, guards, and rollback\n");
    return 0;
}
'''
    with tempfile.TemporaryDirectory(prefix="mdeck153-groupa-") as td:
        td_path = Path(td)
        test_c = td_path / "test_a.c"
        exe = td_path / "test_a"
        cfg_dir = td_path / "docs"
        cfg_dir.mkdir()
        test_c.write_text(c_src)
        run_cmd([
            "clang", "-std=gnu11", "-g", "-O1", "-Wall", "-Wextra", "-Werror",
            "-fsanitize=address,undefined", "-fno-omit-frame-pointer",
            "-DMADEIRA_MEM_POLICY_HOST_TEST=1",
            f"-I{ROOT}",
            str(ROOT / "build/ntdll-unix/memory_policy_ios.c"),
            str(test_c),
            "-lpthread",
            "-o", str(exe),
        ])
        r = run_cmd([str(exe), str(cfg_dir)])
        print(r.stdout.strip())
        assert "[steam-swap] session route=library-client app_id=730" in r.stderr
        assert "[steam-swap] proc-register role=main route=library-client app_id=730" in r.stderr
        assert "mapped_only_not_resident_savings" in r.stderr
        assert "Program Files" not in r.stderr  # redacted: no raw Windows paths in logs!


def test_group_b_real_virtual_swap_core():
    print("=== Group B: Real virtual_ios.c swap-tier core (-DWINE_IOS) + real mmap/sparse file + Donor pool (ASan/UBSan) ===")
    virt = (ROOT / "build/ntdll-unix/virtual_ios.c").read_text()
    begin = virt.index("/* swap-tier core begin")
    end = virt.index("/* swap-tier core end */")
    core = virt[begin:end]
    # Replace `#ifdef __APPLE__` ONLY around the Mach donor pool block so we can supply a
    # real simulated Donor RAM pool on macOS host without needing Mach memory entries from
    # MadeiraMemoryHost.xpc, while keeping every line of ios_swap_map / ios_swap_commit /
    # ios_swap_whole_resv / ios_swap_reserve / ios_swap_release_range / ios_swap_give 100% REAL!
    donor_begin = core.index("#ifdef __APPLE__\nextern kern_return_t mach_vm_map(")
    donor_else = core.index("#else\nstatic uint64_t ios_donor_room( void ) { return 0; }", donor_begin)
    donor_end = core.index("#endif\n/* ml2021: the performance overlay's view", donor_else) + len("#endif")

    sim_donor = r'''
/* Host-test simulated Donor RAM pool (maps anonymous pages with IOS_DONOR_FLAG). */
static uint64_t g_test_donor_cap = 0;
static uint64_t g_test_donor_used = 0;
static unsigned long long ios_donor_bytes, ios_donor_peak, ios_donor_takes, ios_donor_guarded, ios_donor_lost, ios_donor_merges, ios_donor_pieces;
static uint64_t ios_donor_system_free( void ) { return 4096ull << 20; }
static uint64_t ios_donor_room( void ) { return g_test_donor_cap > g_test_donor_used ? g_test_donor_cap - g_test_donor_used : 0; }
static uint64_t ios_donor_take_upto( size_t want, size_t *got ) {
    uint64_t avail = ios_donor_room();
    if (!avail || want == 0) { *got = 0; return (uint64_t)-1; }
    size_t take = want < avail ? want : (size_t)avail;
    take &= ~(size_t)host_page_mask;
    if (!take) { *got = 0; return (uint64_t)-1; }
    uint64_t off = g_test_donor_used;
    g_test_donor_used += take;
    *got = take;
    return off;
}
static int ios_donor_map( char *va, size_t len, int unix_prot, uint64_t off ) {
    (void)off;
    void *p = mmap( va, len, unix_prot, MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0 );
    return p == MAP_FAILED ? -1 : 0;
}
static void ios_donor_give( uint64_t off, size_t len ) {
    (void)off;
    if (ios_donor_bytes >= len) ios_donor_bytes -= len; else ios_donor_bytes = 0;
    if (g_test_donor_used >= len) g_test_donor_used -= len; else g_test_donor_used = 0;
}
'''
    patched_core = core[:donor_begin] + sim_donor + core[donor_end:]
    # Strip #ifdef __APPLE__ around madeira_swap_overlay_stats ios_donor_nreg reference
    patched_core = patched_core.replace(
        "#ifdef __APPLE__\n    if (donor_pool_mb) *donor_pool_mb = ((unsigned long long)__atomic_load_n( &ios_donor_nreg, __ATOMIC_ACQUIRE ) * ios_donor_region) >> 20;\n#else",
        "#if 0\n    (void)donor_pool_mb;\n#else",
    )

    prelude = r'''
#define _GNU_SOURCE
#define WINE_IOS 1
#include <assert.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <signal.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>
#ifndef __APPLE__
#include <stdarg.h>
struct fpunchhole {
    unsigned int fp_flags;
    unsigned int reserved;
    off_t fp_offset;
    off_t fp_length;
};
#define F_PUNCHHOLE 99991
#ifndef MS_KILLPAGES
#define MS_KILLPAGES MS_INVALIDATE
#endif
static int test_fcntl_wrap(int fd, int cmd, ...) {
    va_list ap;
    va_start(ap, cmd);
    if (cmd == F_PUNCHHOLE) {
        struct fpunchhole *ph = va_arg(ap, struct fpunchhole *);
        va_end(ap);
        return fallocate(fd, FALLOC_FL_PUNCH_HOLE | FALLOC_FL_KEEP_SIZE, ph->fp_offset, ph->fp_length);
    }
    int arg = va_arg(ap, int);
    va_end(ap);
    return fcntl(fd, cmd, arg);
}
#define fcntl test_fcntl_wrap
static inline int test_pthread_setname_np(const char *name) {
    return pthread_setname_np(pthread_self(), name);
}
#define pthread_setname_np(name) test_pthread_setname_np(name)
#endif
#include "build/madeira_mem_policy.h"

#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-function"
#include "build/madeira_cfg.h"
#pragma GCC diagnostic pop

/* Allow deterministic mmap failure injection for failure-fallback test. */
static int g_fail_shared_mmap = 0;
static void *test_mmap_wrap(void *addr, size_t len, int prot, int flags, int fd, off_t off) {
    if (g_fail_shared_mmap && (flags & MAP_SHARED) && fd >= 0) {
        errno = ENOMEM;
        return MAP_FAILED;
    }
    return mmap(addr, len, prot, flags, fd, off);
}
#define mmap test_mmap_wrap

static pthread_mutex_t virtual_mutex = PTHREAD_MUTEX_INITIALIZER;
static size_t host_page_mask = 0x3fff; /* 16 KB host page */

#define VPROT_READ             0x01
#define VPROT_WRITE            0x02
#define VPROT_EXEC             0x04
#define VPROT_WRITECOPY        0x08
#define VPROT_GUARD            0x10
#define VPROT_COMMITTED        0x20
#define VPROT_WRITEWATCH       0x40
#define VPROT_ARM64EC          0x0100
#define VPROT_SYSTEM           0x0200
#define VPROT_PLACEHOLDER      0x0400
#define VPROT_FREE_PLACEHOLDER 0x0800
#define SEC_FILE               0x00800000
#define SEC_IMAGE              0x01000000
#define SEC_RESERVE            0x04000000
#define SEC_VALLOC             0x20000000

#define IOS_VIEW_QUARANTINED   0x4
#define IOS_VIEW_WOW_CPU       0x8
#define IOS_VIEW_DEAD_ADVISED  0x10
#define IOS_VIEW_JIT_ALIASED   0x20
#define IOS_VIEW_THREAD_STACK  0x40
#define IOS_VIEW_TEB           0x80

struct file_view {
    void *base;
    size_t size;
    unsigned int protect;
    unsigned int ios_flags;
    void *owner_peb;
    uint32_t owner_gen;
};

static int is_view_valloc(const struct file_view *view) { return (view->protect & SEC_VALLOC) != 0; }
static int get_unix_prot(unsigned int vprot) {
    if (!(vprot & VPROT_COMMITTED)) return PROT_NONE;
    int p = 0;
    if (vprot & VPROT_READ) p |= PROT_READ;
    if (vprot & VPROT_WRITE) p |= PROT_WRITE;
    if (vprot & VPROT_EXEC) p |= PROT_EXEC;
    return p;
}
static unsigned int get_host_page_vprot(const void *addr) { (void)addr; return VPROT_READ | VPROT_WRITE | VPROT_COMMITTED; }
static void *anon_mmap_fixed(void *addr, size_t size, int prot, int flags) {
    (void)flags;
    return mmap(addr, size, prot, MAP_FIXED | MAP_PRIVATE | MAP_ANON, -1, 0);
}
static void mprotect_range(void *base, size_t size, unsigned char set, unsigned char clear) {
    (void)base; (void)size; (void)set; (void)clear;
}

static uintptr_t ios_fex_arena_base_unix = 0x7200000000ULL;
static uintptr_t ios_fex_arena_end_unix  = 0x7204000000ULL;
static void *ios_jit_rx_base_global = (void *)0x7100000000ULL;
static void *ios_jit_rw_base_global = (void *)0x7110000000ULL;
static size_t ios_jit_pool_size_global = 16u << 20;
static int ios_jit_low_overlaps(uintptr_t b, size_t size) { (void)b; (void)size; return 0; }

/* Simulated WoW64 windows & browser identity */
static struct { void *base; size_t size; } ios_wow_windows[4];
static unsigned ios_wow_window_count = 0;
static struct { void *base; } ios_wow_placeholders[1];
static unsigned ios_wow_placeholder_count = 0;
static int ios_wow_window_covering(const void *lo, const void *hi) {
    for (unsigned i = 0; i < ios_wow_window_count; i++) {
        char *wb = (char *)ios_wow_windows[i].base;
        char *we = wb + ios_wow_windows[i].size;
        if (wb && (const char *)lo >= wb && (const char *)hi <= we) return 1;
    }
    return 0;
}

static int g_test_is_chromium = 0;
static int ios_avail_phys_chromium(void) { return g_test_is_chromium; }

static void *g_cur_peb = NULL;
static uint32_t g_cur_gen = 0;
static void *ios_jit_current_peb(void) { return g_cur_peb; }
uint32_t ios_dead_reclaim_peb_gen(void *peb) { return (peb && peb == g_cur_peb) ? g_cur_gen : 0; }

/* Required by ios_swap_footprint_tight in core */
size_t os_proc_available_memory(void) { return 2400ull << 20; }
uint64_t madeira_mem_test_proc_avail(void) { return 2400ull << 20; }
void madeira_memory_notify_wake_server(void) {}

static int g_test_swap_cfg_mode = 1;
static int g_test_swap_cfg_min_mb = 0;
static unsigned long long ios_swap_footprint_mb(void) { return 1024; }
static void ios_swap_cfg(int *mode, int *min_mb) {
    if (mode) *mode = g_test_swap_cfg_mode;
    if (min_mb) *min_mb = g_test_swap_cfg_min_mb;
}
static unsigned long long ios_swap_disk_used(void);
'''

    harness = r'''
#undef mmap

static unsigned long long ios_swap_disk_used(void) {
    struct stat st;
    if (ios_swap_fd < 0 || fstat(ios_swap_fd, &st) != 0) return 0;
    return st.st_blocks > 0 ? (unsigned long long)st.st_blocks * 512ull : 0ull;
}

typedef int (*madeira_mem_test_steam_fs_fn)(uint64_t *disk_used, uint64_t *fs_avail, int *fs_valid);
extern void madeira_mem_policy_test_set_steam_fs_override(madeira_mem_test_steam_fs_fn fn);

static int g_fs_override_on = 0;
static uint64_t g_fs_override_disk_used = 0;
static uint64_t g_fs_override_avail = 8192ull << 20;
static int g_fs_override_valid = 1;

static int test_fs_override(uint64_t *disk_used, uint64_t *fs_avail, int *fs_valid) {
    if (!g_fs_override_on) return 0;
    *disk_used = g_fs_override_disk_used;
    *fs_avail = g_fs_override_avail;
    *fs_valid = g_fs_override_valid;
    return 1;
}

static void to_utf16(const char *s, uint16_t *out, size_t *out_len) {
    size_t n = strlen(s);
    for (size_t i = 0; i < n; i++) out[i] = (unsigned char)s[i];
    *out_len = n;
}

/* Allocate a real anonymous region inside the 64-bit guest band [0x7000000000, 0x7c00000000)
 * using mmap(hint) with fallback to verifying real VA placement. On arm64 macOS,
 * fixed guest band hints like 0x7050000000 succeed cleanly in the 47-bit user VA space! */
static void *alloc_guest_va(uintptr_t hint, size_t size) {
    void *p = mmap((void *)hint, size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(p != MAP_FAILED);
    return p;
}

static int find_extent_kind(const void *va) {
    /* Returns: 0 = not backed (anonymous), 1 = file-backed, 2 = donor RAM */
    for (unsigned i = 0; i < ios_swap_n; i++) {
        if (ios_swap_ext[i].va == (const char *)va) {
            return (ios_swap_ext[i].off & IOS_DONOR_FLAG) ? 2 : 1;
        }
    }
    return 0;
}

static void write_cfg_file(const char *dir, const char *body) {
    char path[512];
    snprintf(path, sizeof(path), "%s/madeira.cfg", dir);
    FILE *f = fopen(path, "w");
    assert(f != NULL);
    fputs(body, f);
    fclose(f);
    setenv("MADEIRA_DOCS_DIR", dir, 1);
    madeira_mem_policy_reload_config();
}

static void fill_pattern(void *p, size_t len, uint64_t seed) {
    uint64_t *w = (uint64_t *)p;
    for (size_t i = 0; i < len / 8; i++) w[i] = seed ^ ((uint64_t)i * 0x9e3779b97f4a7c15ULL);
}

static void check_pattern(const void *p, size_t len, uint64_t seed) {
    const uint64_t *w = (const uint64_t *)p;
    for (size_t i = 0; i < len / 8; i++) {
        uint64_t exp = seed ^ ((uint64_t)i * 0x9e3779b97f4a7c15ULL);
        assert(w[i] == exp);
    }
}

static void check_zero(const void *p, size_t len) {
    const uint64_t *w = (const uint64_t *)p;
    for (size_t i = 0; i < len / 8; i++) assert(w[i] == 0);
}

int main(int argc, char **argv) {
    assert(argc == 2);
    const char *tmpdir = argv[1];
    char swap_path[512];
    snprintf(swap_path, sizeof(swap_path), "%s/madeira-swap.bin", tmpdir);
    int fd = open(swap_path, O_RDWR | O_CREAT | O_TRUNC, 0600);
    assert(fd >= 0);
    close(fd);

    /* Configure explicit swap-x64 = 1 (Donor RAM first globally!) + steam-launcher-swap = 1 */
    write_cfg_file(tmpdir, "swap-x64 = 1\nsteam-launcher-swap = 1\nsteam-launcher-swap-min-mb = 1\n");

    setenv("MADEIRA_SWAP_FILE", swap_path, 1);
    setenv("MADEIRA_SWAP_MB", "128", 1); /* 128 MB real sparse backing file */
    setenv("MADEIRA_SWAP_PUNCH_DEFER", "0", 1); /* synchronous F_PUNCHHOLE for deterministic checks */
    unsetenv("MADEIRA_SWAP_COVERAGE");
    ios_swap_init();
    unlink(swap_path);
    assert(ios_swap_fd >= 0 && !ios_swap_donor_only);
    assert(ios_swap_min == (8u << 20)); /* Global classic floor stays 8 MB! */

    /* Arm simulated 64 MB Donor RAM pool */
    g_test_donor_cap = 64ull << 20;
    g_test_donor_used = 0;
    madeira_mem_policy_test_set_steam_fs_override(test_fs_override);
    g_fs_override_on = 1;
    g_fs_override_disk_used = 0;
    g_fs_override_avail = 8192ull << 20;
    g_fs_override_valid = 1;

    /* Start library-client Steam game launch session (App 730 = CS2) */
    madeira_mem_policy_session_reset();
    madeira_mem_policy_set_steam_launcher_session(1, 730, "C:\\Program Files\\Steam Client");

    void *peb_steam = (void *)0x10010000ULL;
    void *peb_svc   = (void *)0x10020000ULL;
    void *peb_web   = (void *)0x10030000ULL;
    void *peb_aux   = (void *)0x10040000ULL;
    void *peb_cs2   = (void *)0x20010000ULL;

    uint16_t u16[256];
    size_t ulen = 0;
    to_utf16("C:\\Program Files\\Steam Client\\steam.exe", u16, &ulen);
    assert(madeira_mem_policy_register_process_utf16(peb_steam, 1, u16, ulen) == MADEIRA_STEAM_ROLE_MAIN);
    to_utf16("C:\\Program Files\\Steam Client\\bin\\steamservice.exe", u16, &ulen);
    assert(madeira_mem_policy_register_process_utf16(peb_svc, 2, u16, ulen) == MADEIRA_STEAM_ROLE_SERVICE);
    to_utf16("C:\\Program Files\\Steam Client\\bin\\cef\\cef.win64\\steamwebhelper.exe", u16, &ulen);
    assert(madeira_mem_policy_register_process_utf16(peb_web, 3, u16, ulen) == MADEIRA_STEAM_ROLE_WEBHELPER);
    to_utf16("C:\\Program Files\\Steam Client\\steamerrorreporter64.exe", u16, &ulen);
    assert(madeira_mem_policy_register_process_utf16(peb_aux, 4, u16, ulen) == MADEIRA_STEAM_ROLE_AUX);
    to_utf16("C:\\Program Files\\Steam Client\\steamapps\\common\\Counter-Strike Global Offensive\\game\\bin\\win64\\cs2.exe", u16, &ulen);
    assert(madeira_mem_policy_register_process_utf16(peb_cs2, 5, u16, ulen) == MADEIRA_STEAM_ROLE_NONE);

    unsigned int rw = VPROT_READ | VPROT_WRITE | VPROT_COMMITTED;
    uintptr_t cursor = 0x7050000000ULL;

    /* 1. steam.exe hits file-first from t=0 even with swap-x64 = 1 (both 2 MB subfloor and 16 MB >= global floor). */
    g_cur_peb = peb_steam; g_cur_gen = 1; g_test_is_chromium = 0;
    void *b_steam_2m = alloc_guest_va(cursor, 2u << 20); cursor += 4u << 20;
    assert((uintptr_t)b_steam_2m >= 0x7000000000ULL && (uintptr_t)b_steam_2m < 0x7c00000000ULL);
    struct file_view v_steam_2m = { b_steam_2m, 2u << 20, SEC_VALLOC, 0, peb_steam, 1 };
    ios_swap_commit(b_steam_2m, 2u << 20, rw, &v_steam_2m);
    assert(find_extent_kind(b_steam_2m) == 1); /* FILE-BACKED! */
    assert(ios_donor_bytes == 0);              /* ZERO Donor RAM taken! */

    void *b_steam_16m = alloc_guest_va(cursor, 16u << 20); cursor += 20u << 20;
    struct file_view v_steam_16m = { b_steam_16m, 16u << 20, SEC_VALLOC, 0, peb_steam, 1 };
    ios_swap_commit(b_steam_16m, 16u << 20, rw, &v_steam_16m);
    assert(find_extent_kind(b_steam_16m) == 1); /* FILE-BACKED despite swap-x64 = 1! */
    assert(ios_donor_bytes == 0);

    /* Below Steam min (512 KB < 1 MB) stays anonymous */
    void *b_steam_512k = alloc_guest_va(cursor, 512u << 10); cursor += 2u << 20;
    struct file_view v_steam_512k = { b_steam_512k, 512u << 10, SEC_VALLOC, 0, peb_steam, 1 };
    ios_swap_commit(b_steam_512k, 512u << 10, rw, &v_steam_512k);
    assert(find_extent_kind(b_steam_512k) == 0);

    /* 2. steamservice.exe, steamwebhelper.exe, and aux also prefer swap file. */
    g_cur_peb = peb_svc; g_cur_gen = 2; g_test_is_chromium = 0;
    void *b_svc_2m = alloc_guest_va(cursor, 2u << 20); cursor += 4u << 20;
    struct file_view v_svc_2m = { b_svc_2m, 2u << 20, SEC_VALLOC, 0, peb_svc, 2 };
    ios_swap_commit(b_svc_2m, 2u << 20, rw, &v_svc_2m);
    assert(find_extent_kind(b_svc_2m) == 1);

    g_cur_peb = peb_web; g_cur_gen = 3; g_test_is_chromium = 1;
    void *b_web_4m = alloc_guest_va(cursor, 4u << 20); cursor += 8u << 20;
    struct file_view v_web_4m = { b_web_4m, 4u << 20, SEC_VALLOC, 0, peb_web, 3 };
    ios_swap_commit(b_web_4m, 4u << 20, rw, &v_web_4m);
    assert(find_extent_kind(b_web_4m) == 1);

    g_cur_peb = peb_aux; g_cur_gen = 4; g_test_is_chromium = 0;
    void *b_aux_2m = alloc_guest_va(cursor, 2u << 20); cursor += 4u << 20;
    struct file_view v_aux_2m = { b_aux_2m, 2u << 20, SEC_VALLOC, 0, peb_aux, 4 };
    ios_swap_commit(b_aux_2m, 2u << 20, rw, &v_aux_2m);
    assert(find_extent_kind(b_aux_2m) == 1);
    assert(ios_donor_bytes == 0);

    /* 3. Child cs2.exe does NOT inherit Steam role: 2 MB stays anonymous (global 8 MB intact),
     *    and 16 MB gets Donor RAM FIRST (respecting swap-x64 = 1)! */
    g_cur_peb = peb_cs2; g_cur_gen = 5; g_test_is_chromium = 0;
    void *b_cs2_2m = alloc_guest_va(cursor, 2u << 20); cursor += 4u << 20;
    struct file_view v_cs2_2m = { b_cs2_2m, 2u << 20, SEC_VALLOC, 0, peb_cs2, 5 };
    ios_swap_commit(b_cs2_2m, 2u << 20, rw, &v_cs2_2m);
    assert(find_extent_kind(b_cs2_2m) == 0); /* Global 8 MB threshold untouched! */

    void *b_cs2_16m = alloc_guest_va(cursor, 16u << 20); cursor += 20u << 20;
    struct file_view v_cs2_16m = { b_cs2_16m, 16u << 20, SEC_VALLOC, 0, peb_cs2, 5 };
    ios_swap_commit(b_cs2_16m, 16u << 20, rw, &v_cs2_16m);
    assert(find_extent_kind(b_cs2_16m) == 2); /* DONOR RAM FIRST! */
    assert(ios_donor_bytes == (16u << 20));

    /* 4. Protected views, special flags, FEX/JIT, foreign owner, active overlap: ALL untouched! */
    g_cur_peb = peb_steam; g_cur_gen = 1; g_test_is_chromium = 0;
    void *b_prot = alloc_guest_va(cursor, 4u << 20); cursor += 8u << 20;
    struct file_view v_prot = { b_prot, 4u << 20, SEC_VALLOC, 0, peb_steam, 1 };
    ios_swap_commit(b_prot, 4u << 20, rw | VPROT_EXEC, &v_prot);
    assert(find_extent_kind(b_prot) == 0);
    ios_swap_commit(b_prot, 4u << 20, rw | VPROT_GUARD, &v_prot);
    assert(find_extent_kind(b_prot) == 0);
    ios_swap_commit(b_prot, 4u << 20, rw | VPROT_WRITECOPY, &v_prot);
    assert(find_extent_kind(b_prot) == 0);
    ios_swap_commit(b_prot, 4u << 20, VPROT_READ | VPROT_COMMITTED, &v_prot);
    assert(find_extent_kind(b_prot) == 0);

    struct file_view v_img = { b_prot, 4u << 20, SEC_VALLOC | SEC_IMAGE, 0, peb_steam, 1 };
    ios_swap_commit(b_prot, 4u << 20, rw, &v_img);
    assert(find_extent_kind(b_prot) == 0);
    struct file_view v_file = { b_prot, 4u << 20, SEC_VALLOC | SEC_FILE, 0, peb_steam, 1 };
    ios_swap_commit(b_prot, 4u << 20, rw, &v_file);
    assert(find_extent_kind(b_prot) == 0);
    struct file_view v_teb = { b_prot, 4u << 20, SEC_VALLOC, IOS_VIEW_TEB, peb_steam, 1 };
    ios_swap_commit(b_prot, 4u << 20, rw, &v_teb);
    assert(find_extent_kind(b_prot) == 0);
    struct file_view v_stk = { b_prot, 4u << 20, SEC_VALLOC, IOS_VIEW_THREAD_STACK, peb_steam, 1 };
    ios_swap_commit(b_prot, 4u << 20, rw, &v_stk);
    assert(find_extent_kind(b_prot) == 0);
    struct file_view v_jit = { b_prot, 4u << 20, SEC_VALLOC, IOS_VIEW_JIT_ALIASED, peb_steam, 1 };
    ios_swap_commit(b_prot, 4u << 20, rw, &v_jit);
    assert(find_extent_kind(b_prot) == 0);
    struct file_view v_fex = { (void *)0x7200100000ULL, 4u << 20, SEC_VALLOC, 0, peb_steam, 1 };
    ios_swap_commit((void *)0x7200100000ULL, 4u << 20, rw, &v_fex);
    assert(find_extent_kind((void *)0x7200100000ULL) == 0);
    /* Foreign owner (cs2 view while steam thread running): refused! */
    struct file_view v_foreign = { b_prot, 4u << 20, SEC_VALLOC, 0, peb_cs2, 5 };
    ios_swap_commit(b_prot, 4u << 20, rw, &v_foreign);
    assert(find_extent_kind(b_prot) == 0);

    /* Active overlap: re-committing already file-backed b_steam_2m does NOT create a duplicate extent. */
    unsigned n_before = ios_swap_n;
    ios_swap_commit(b_steam_2m, 2u << 20, rw, &v_steam_2m);
    assert(ios_swap_n == n_before);

    /* 5. 32-bit safety boundary: allocation inside WoW64 window keeps Donor-RAM-only rule! */
    void *b_wow_8m = alloc_guest_va(cursor, 8u << 20); cursor += 12u << 20;
    ios_wow_windows[0].base = b_wow_8m;
    ios_wow_windows[0].size = 8u << 20;
    ios_wow_window_count = 1;
    struct file_view v_wow = { b_wow_8m, 8u << 20, SEC_VALLOC, 0, peb_steam, 1 };
    ios_swap_commit(b_wow_8m, 8u << 20, rw, &v_wow);
    assert(find_extent_kind(b_wow_8m) == 2); /* Donor RAM ONLY, NEVER swap file! */
    ios_wow_window_count = 0;

    /* 6. Failure fallbacks:
     *    6a) Disk guard: subfloor 2 MB stays ANONYMOUS (no Donor steal), 8 MB falls back to Donor RAM. */
    g_fs_override_avail = 400ull << 20; /* < 1 GiB reserve -> DISK_GUARD */
    unsigned long long donor_before = ios_donor_bytes;
    void *b_dg_2m = alloc_guest_va(cursor, 2u << 20); cursor += 4u << 20;
    struct file_view v_dg_2m = { b_dg_2m, 2u << 20, SEC_VALLOC, 0, peb_steam, 1 };
    ios_swap_commit(b_dg_2m, 2u << 20, rw, &v_dg_2m);
    assert(find_extent_kind(b_dg_2m) == 0); /* Subfloor stays anonymous! */
    assert(ios_donor_bytes == donor_before);

    void *b_dg_8m = alloc_guest_va(cursor, 8u << 20); cursor += 12u << 20;
    struct file_view v_dg_8m = { b_dg_8m, 8u << 20, SEC_VALLOC, 0, peb_steam, 1 };
    ios_swap_commit(b_dg_8m, 8u << 20, rw, &v_dg_8m);
    assert(find_extent_kind(b_dg_8m) == 2); /* >= 8 MB safely falls back to Donor RAM! */

    /*    6b) Cap guard: subfloor stays anonymous */
    g_fs_override_avail = 8192ull << 20;
    g_fs_override_disk_used = 120ull << 20; /* 128 MB cap -> 16 MB margin -> max 112 MB */
    donor_before = ios_donor_bytes;
    void *b_cg_2m = alloc_guest_va(cursor, 2u << 20); cursor += 4u << 20;
    struct file_view v_cg_2m = { b_cg_2m, 2u << 20, SEC_VALLOC, 0, peb_steam, 1 };
    ios_swap_commit(b_cg_2m, 2u << 20, rw, &v_cg_2m);
    assert(find_extent_kind(b_cg_2m) == 0);
    assert(ios_donor_bytes == donor_before);
    g_fs_override_disk_used = 0;

    /*    6c) mmap failure: safe anonymous fallback, no crash, no leak */
    g_fail_shared_mmap = 1;
    void *b_mf_2m = alloc_guest_va(cursor, 2u << 20); cursor += 4u << 20;
    struct file_view v_mf_2m = { b_mf_2m, 2u << 20, SEC_VALLOC, 0, peb_steam, 1 };
    ios_swap_commit(b_mf_2m, 2u << 20, rw, &v_mf_2m);
    assert(find_extent_kind(b_mf_2m) == 0);
    g_fail_shared_mmap = 0;

    /*    6d) File full + browser file_only preservation */
    uint64_t saved_bump = ios_swap_bump;
    ios_swap_bump = ios_swap_logical; /* force file offset space full */
    /* steamwebhelper.exe 8 MB must NEVER steal Donor RAM even when file is full! */
    g_cur_peb = peb_web; g_cur_gen = 3; g_test_is_chromium = 1;
    donor_before = ios_donor_bytes;
    void *b_web_full = alloc_guest_va(cursor, 8u << 20); cursor += 12u << 20;
    struct file_view v_web_full = { b_web_full, 8u << 20, SEC_VALLOC, 0, peb_web, 3 };
    ios_swap_commit(b_web_full, 8u << 20, rw, &v_web_full);
    assert(find_extent_kind(b_web_full) == 0);
    assert(ios_donor_bytes == donor_before);
    /* steam.exe 8 MB falls back to Donor RAM when file is full */
    g_cur_peb = peb_steam; g_cur_gen = 1; g_test_is_chromium = 0;
    void *b_st_full = alloc_guest_va(cursor, 8u << 20); cursor += 12u << 20;
    struct file_view v_st_full = { b_st_full, 8u << 20, SEC_VALLOC, 0, peb_steam, 1 };
    ios_swap_commit(b_st_full, 8u << 20, rw, &v_st_full);
    assert(find_extent_kind(b_st_full) == 2); /* Donor fallback */
    ios_swap_bump = saved_bump;

    /*    6e) donor-only mode: subfloor stays anonymous, 8 MB uses Donor RAM */
    ios_swap_donor_only = 1;
    donor_before = ios_donor_bytes;
    void *b_do_2m = alloc_guest_va(cursor, 2u << 20); cursor += 4u << 20;
    struct file_view v_do_2m = { b_do_2m, 2u << 20, SEC_VALLOC, 0, peb_steam, 1 };
    ios_swap_commit(b_do_2m, 2u << 20, rw, &v_do_2m);
    assert(find_extent_kind(b_do_2m) == 0);
    assert(ios_donor_bytes == donor_before);
    ios_swap_donor_only = 0;

    /* 7. Disabled (steam-launcher-swap = 0) & Wrong route (INACTIVE): original swap-x64=1 behavior! */
    write_cfg_file(tmpdir, "swap-x64 = 1\nsteam-launcher-swap = 0\n");
    void *b_off_8m = alloc_guest_va(cursor, 8u << 20); cursor += 12u << 20;
    struct file_view v_off_8m = { b_off_8m, 8u << 20, SEC_VALLOC, 0, peb_steam, 1 };
    ios_swap_commit(b_off_8m, 8u << 20, rw, &v_off_8m);
    assert(find_extent_kind(b_off_8m) == 2); /* Back to Donor RAM first! */
    void *b_off_2m = alloc_guest_va(cursor, 2u << 20); cursor += 4u << 20;
    struct file_view v_off_2m = { b_off_2m, 2u << 20, SEC_VALLOC, 0, peb_steam, 1 };
    ios_swap_commit(b_off_2m, 2u << 20, rw, &v_off_2m);
    assert(find_extent_kind(b_off_2m) == 0); /* Global 8 MB threshold restored! */

    /* Re-enable, check snapshot counters before clearing */
    struct madeira_steam_swap_snapshot snap;
    madeira_mem_policy_steam_launcher_snapshot(&snap);
    assert(snap.file_mapped_bytes == ((2u + 16u + 2u + 4u + 2u) << 20));
    assert(snap.role_file_mapped_bytes[MADEIRA_STEAM_ROLE_MAIN] == ((2u + 16u) << 20));
    assert(snap.role_file_mapped_bytes[MADEIRA_STEAM_ROLE_SERVICE] == (2u << 20));
    assert(snap.role_file_mapped_bytes[MADEIRA_STEAM_ROLE_WEBHELPER] == (4u << 20));
    assert(snap.role_file_mapped_bytes[MADEIRA_STEAM_ROLE_AUX] == (2u << 20));
    assert(snap.donor_fallback_bytes >= (16u << 20));
    assert(snap.anon_fallback_bytes >= (14u << 20));
    assert(snap.reason_counts[MADEIRA_STEAM_SWAP_REASON_DISK_GUARD] >= 2);
    assert(snap.reason_counts[MADEIRA_STEAM_SWAP_REASON_CAP_GUARD] >= 1);
    assert(snap.reason_counts[MADEIRA_STEAM_SWAP_REASON_MMAP_FAIL] >= 1);
    assert(snap.reason_counts[MADEIRA_STEAM_SWAP_REASON_FILE_FULL] >= 2);
    assert(snap.reason_counts[MADEIRA_STEAM_SWAP_REASON_DONOR_ONLY] >= 1);
    assert(snap.reason_counts[MADEIRA_STEAM_SWAP_REASON_WOW32] >= 1);
    assert(snap.reason_counts[MADEIRA_STEAM_SWAP_REASON_UNCERTAIN_IDENTITY] >= 1);

    /* Release everything from phase 1 before data-integrity & session-reset cycle */
    ios_swap_release_range(b_steam_2m, 2u << 20, 0);
    ios_swap_release_range(b_steam_16m, 16u << 20, 0);
    ios_swap_release_range(b_svc_2m, 2u << 20, 0);
    ios_swap_release_range(b_web_4m, 4u << 20, 0);
    ios_swap_release_range(b_aux_2m, 2u << 20, 0);
    ios_swap_release_range(b_cs2_16m, 16u << 20, 0);
    ios_swap_release_range(b_wow_8m, 8u << 20, 0);
    ios_swap_release_range(b_dg_8m, 8u << 20, 0);
    ios_swap_release_range(b_st_full, 8u << 20, 0);
    ios_swap_release_range(b_off_8m, 8u << 20, 0);
    assert(ios_swap_n == 0 && ios_swap_bytes == 0 && ios_donor_bytes == 0);

    /* 8. Multi-cycle real file-backed alloc -> write -> read -> release (F_PUNCHHOLE) -> re-alloc
     *    data-integrity verification with real fstat/fstatvfs (override OFF!). */
    g_fs_override_on = 0;
    write_cfg_file(tmpdir, "swap-x64 = 1\nmemory-auto = 1\nsteam-launcher-swap = 1\nsteam-launcher-swap-min-mb = 1\n");
    madeira_mem_policy_session_reset();
    madeira_mem_policy_set_steam_launcher_session(1, 730, "C:\\Program Files\\Steam Client");
    to_utf16("C:\\Program Files\\Steam Client\\steam.exe", u16, &ulen);
    assert(madeira_mem_policy_register_process_utf16(peb_steam, 100, u16, ulen) == MADEIRA_STEAM_ROLE_MAIN);
    g_cur_peb = peb_steam; g_cur_gen = 100; g_test_is_chromium = 0;

    void *blk[4];
    size_t blen[4] = { 1u << 20, 2u << 20, 4u << 20, 8u << 20 };
    struct file_view bv[4];
    for (int i = 0; i < 4; i++) {
        blk[i] = alloc_guest_va(cursor, blen[i]); cursor += 12u << 20;
        bv[i] = (struct file_view){ blk[i], blen[i], SEC_VALLOC, 0, peb_steam, 100 };
        ios_swap_commit(blk[i], blen[i], rw, &bv[i]);
        assert(find_extent_kind(blk[i]) == 1);
        check_zero(blk[i], blen[i]);
        fill_pattern(blk[i], blen[i], 0xA5000000ULL + (uint64_t)i);
    }
    for (int i = 0; i < 4; i++) check_pattern(blk[i], blen[i], 0xA5000000ULL + (uint64_t)i);

    /* Free blocks 0 and 2 (real F_PUNCHHOLE); verify live blocks 1 and 3 remain 100% intact! */
    ios_swap_release_range(blk[0], blen[0], 0);
    ios_swap_release_range(blk[2], blen[2], 0);
    check_pattern(blk[1], blen[1], 0xA5000001ULL);
    check_pattern(blk[3], blen[3], 0xA5000003ULL);

    /* Re-allocate 1 MB and 4 MB (reuses punched file offsets!); verify zero-fill and new pattern! */
    void *re0 = alloc_guest_va(cursor, 1u << 20); cursor += 4u << 20;
    struct file_view rve0 = { re0, 1u << 20, SEC_VALLOC, 0, peb_steam, 100 };
    ios_swap_commit(re0, 1u << 20, rw, &rve0);
    assert(find_extent_kind(re0) == 1);
    check_zero(re0, 1u << 20);
    fill_pattern(re0, 1u << 20, 0xBEEF0001ULL);

    void *re2 = alloc_guest_va(cursor, 4u << 20); cursor += 8u << 20;
    struct file_view rve2 = { re2, 4u << 20, SEC_VALLOC, 0, peb_steam, 100 };
    ios_swap_commit(re2, 4u << 20, rw, &rve2);
    assert(find_extent_kind(re2) == 1);
    check_zero(re2, 4u << 20);
    fill_pattern(re2, 4u << 20, 0xBEEF0002ULL);

    check_pattern(blk[1], blen[1], 0xA5000001ULL);
    check_pattern(blk[3], blen[3], 0xA5000003ULL);
    check_pattern(re0, 1u << 20, 0xBEEF0001ULL);
    check_pattern(re2, 4u << 20, 0xBEEF0002ULL);

    ios_swap_release_range(blk[1], blen[1], 0);
    ios_swap_release_range(blk[3], blen[3], 0);
    ios_swap_release_range(re0, 1u << 20, 0);
    ios_swap_release_range(re2, 4u << 20, 0);
    assert(ios_swap_n == 0 && ios_swap_bytes == 0);

    /* 9. Session clear -> new standalone Steam session (INACTIVE route) with same PEB VA:
     *    no stale route leaks; 8 MB goes back to Donor RAM first! */
    madeira_mem_policy_clear_steam_launcher_session();
    madeira_mem_policy_session_reset();
    assert(madeira_mem_policy_register_process_utf16(peb_steam, 101, u16, ulen) == MADEIRA_STEAM_ROLE_NONE);
    g_cur_peb = peb_steam; g_cur_gen = 101;
    void *b_alone_8m = alloc_guest_va(cursor, 8u << 20); cursor += 12u << 20;
    struct file_view v_alone_8m = { b_alone_8m, 8u << 20, SEC_VALLOC, 0, peb_steam, 101 };
    ios_swap_commit(b_alone_8m, 8u << 20, rw, &v_alone_8m);
    assert(find_extent_kind(b_alone_8m) == 2); /* Donor RAM (standalone Steam untouched)! */
    ios_swap_release_range(b_alone_8m, 8u << 20, 0);

    /* 10. No swap file (ios_swap_fd < 0): safe immediate return, never opens a file. */
    close(ios_swap_fd);
    ios_swap_fd = -1;
    madeira_mem_policy_set_steam_launcher_session(1, 730, "C:\\Program Files\\Steam Client");
    assert(madeira_mem_policy_register_process_utf16(peb_steam, 102, u16, ulen) == MADEIRA_STEAM_ROLE_MAIN);
    g_cur_peb = peb_steam; g_cur_gen = 102;
    void *b_nofd = alloc_guest_va(cursor, 8u << 20);
    struct file_view v_nofd = { b_nofd, 8u << 20, SEC_VALLOC, 0, peb_steam, 102 };
    ios_swap_commit(b_nofd, 8u << 20, rw, &v_nofd);
    assert(ios_swap_fd == -1 && ios_swap_n == 0);
    madeira_mem_policy_clear_steam_launcher_session();

    printf("PASS: Group B real virtual_ios.c swap-tier core (-DWINE_IOS), fallbacks, boundaries, and F_PUNCHHOLE data integrity\n");
    return 0;
}
'''
    with tempfile.TemporaryDirectory(prefix="mdeck153-groupb-") as td:
        td_path = Path(td)
        src_c = td_path / "swap_b.c"
        exe = td_path / "swap_b"
        cfg_dir = td_path / "docs"
        cfg_dir.mkdir()
        src_c.write_text(prelude + patched_core + harness)
        # On Linux x86_64, ASan's low-shadow gap occupies 0x7000000000..0x7c00000000,
        # colliding with the 64-bit guest VA band exercised by Group B. Keep full
        # ASan+UBSan on Darwin/arm64 and UBSan on Linux x86_64.
        san_flag = "-fsanitize=address,undefined" if sys.platform == "darwin" else "-fsanitize=undefined"
        run_cmd([
            "clang", "-std=gnu11", "-g", "-O1", "-Wall", "-Wno-unused-function",
            san_flag, "-fno-omit-frame-pointer",
            "-DMADEIRA_MEM_POLICY_HOST_TEST=1",
            f"-I{ROOT}",
            str(ROOT / "build/ntdll-unix/memory_policy_ios.c"),
            str(src_c),
            "-lpthread",
            "-o", str(exe),
        ])
        r = run_cmd([str(exe), str(cfg_dir)])
        print(r.stdout.strip())
        assert "mapped_only_not_resident_savings" in r.stderr


def test_group_c_swift_routing_and_migration():
    print("=== Group C: Production Swift launcherSwapSession routing, 152->153 migration & source wiring ===")
    steam_src = (ROOT / "app/Madeira/SteamClient.swift").read_text()
    # Extract LauncherSwapSession + launcherSwapSession(for:) verbatim from production SteamClient.swift
    m_fn = re.search(
        r"(    struct LauncherSwapSession: Equatable \{.*?    static func launcherSwapSession\(for entry: LibraryEntry\?\) -> LauncherSwapSession\? \{.*?\n    \})",
        steam_src,
        re.S,
    )
    assert m_fn is not None, "Could not locate launcherSwapSession in SteamClient.swift"
    launcher_fn_snippet = m_fn.group(1)

    swift_driver = f'''
import Foundation

struct LibraryEntry {{
    var id: UUID
    var relativePath: String
    var arguments: String = ""
    var desktop: Bool? = nil
    var steamAppID: Int? = nil
    var steamClientAppID: Int? = nil
}}

enum SteamClient {{
    static let clientID = UUID(uuidString: "A6E7B9C1-5F2B-4E9B-8C7D-3F2A1B4C5D6E")!
    static let installerID = UUID(uuidString: "52C0A4B8-9C6D-4B48-9B3C-6F1A4B2E9D10")!
    static func owns(_ entry: LibraryEntry) -> Bool {{ entry.id == clientID || entry.id == installerID }}
{launcher_fn_snippet}
}}

func check(_ cond: @autoclosure () -> Bool, _ msg: String) {{
    if !cond() {{
        fputs("FAIL: \\(msg)\\n", stderr)
        exit(1)
    }}
}}

// 1. Production SteamClient.launcherSwapSession(for:) routing matrix
let valid64 = LibraryEntry(id: SteamClient.clientID, relativePath: "Program Files/Steam Client/steam.exe",
                           arguments: "-silent -applaunch 730", steamClientAppID: 730)
check(SteamClient.launcherSwapSession(for: valid64) == .init(appID: 730, clientWindowsDir: "C:\\\\Program Files\\\\Steam Client"),
      "mdeck library Steam 64-bit game wrapper activates session")

let valid32 = LibraryEntry(id: SteamClient.clientID, relativePath: "Program Files/Steam Client32/steam.exe",
                           arguments: "-silent -applaunch 730", steamClientAppID: 730)
check(SteamClient.launcherSwapSession(for: valid32) == .init(appID: 730, clientWindowsDir: "C:\\\\Program Files\\\\Steam Client32"),
      "mdeck library Steam 32-bit wrapper resolves Steam Client32 dir")

let standaloneSteam = LibraryEntry(id: SteamClient.clientID, relativePath: "Program Files/Steam Client/steam.exe",
                                   arguments: "-silent -applaunch 730", steamClientAppID: nil)
check(SteamClient.launcherSwapSession(for: standaloneSteam) == nil,
      "standalone Steam stays inactive even if args contain -silent -applaunch")

let installer = LibraryEntry(id: SteamClient.installerID, relativePath: "Program Files/Steam Client/steam.exe",
                             steamClientAppID: 730)
check(SteamClient.launcherSwapSession(for: installer) == nil, "installer entry stays inactive")

let desktop = LibraryEntry(id: SteamClient.clientID, relativePath: "Program Files/Steam Client/steam.exe",
                           desktop: true, steamClientAppID: 730)
check(SteamClient.launcherSwapSession(for: desktop) == nil, "Desktop entry stays inactive even with stale steamClientAppID")

let directExe = LibraryEntry(id: UUID(), relativePath: "Games/MyGame/game.exe",
                             arguments: "-silent -applaunch 730", steamClientAppID: 730)
check(SteamClient.launcherSwapSession(for: directExe) == nil, "direct EXE stays inactive")

let directSteamGame = LibraryEntry(id: SteamClient.clientID, relativePath: "Program Files/Steam Client/steam.exe",
                                   steamAppID: 730, steamClientAppID: 730)
check(SteamClient.launcherSwapSession(for: directSteamGame) == nil, "entry carrying steamAppID stays inactive")

let dockSteam = LibraryEntry(id: SteamClient.clientID, relativePath: "Program Files (x86)/Steam/steam.exe",
                             steamClientAppID: 730)
check(SteamClient.launcherSwapSession(for: dockSteam) == nil, "Madeira Dock steam.exe path stays inactive")

check(SteamClient.launcherSwapSession(for: nil) == nil, "nil profile (dev UI) stays inactive")
check(SteamClient.launcherSwapSession(for: LibraryEntry(id: SteamClient.clientID, relativePath: "Program Files/Steam Client/steam.exe", steamClientAppID: 0)) == nil,
      "appID=0 stays inactive")
check(SteamClient.launcherSwapSession(for: LibraryEntry(id: SteamClient.clientID, relativePath: "Program Files/Steam Client/steam.exe", steamClientAppID: -5)) == nil,
      "negative appID stays inactive")
check(SteamClient.launcherSwapSession(for: LibraryEntry(id: SteamClient.clientID, relativePath: "Program Files/Steam Client/steam.exe", steamClientAppID: Int(UInt32.max))) == nil,
      "UInt32.max appID stays inactive")

// 2. Build 152 -> 153 incremental migration, preservation, idempotency, downgrade/re-upgrade, rollback
let fm = FileManager.default
func makeEnv(_ name: String) -> (root: URL, docs: URL, support: URL, cfg: URL) {{
    let root = fm.temporaryDirectory.appendingPathComponent("mdeck153-cfg-\\(name)-\\(UUID().uuidString)")
    let docs = root.appendingPathComponent("Documents")
    let support = root.appendingPathComponent("Support")
    try! fm.createDirectory(at: docs, withIntermediateDirectories: true)
    try! fm.createDirectory(at: support, withIntermediateDirectories: true)
    return (root, docs, support, docs.appendingPathComponent("madeira.cfg"))
}}

// 2a. Clean install at Build 153
let eClean = makeEnv("clean")
defer {{ try? fm.removeItem(at: eClean.root) }}
let sClean = SettingsFile(eClean.cfg)
try! sClean.install(build: "153", support: eClean.support, defaults: MadeiraConfig.defaults(steam: "dxmt = a=1\\n"), legacy: [:])
let cleanVals = sClean.values("global")
check(cleanVals["steam-launcher-swap"] == "1", "clean install sets steam-launcher-swap = 1")
check(cleanVals["memory-auto"] == "0", "clean install preserves memory-auto = 0")
check(cleanVals["swap-mb"] == "4096", "clean install preserves swap-mb = 4096")
check(cleanVals["donor-pool-mb"] == "6144", "clean install preserves donor-pool-mb = 6144")

// 2b. Upgrade 152 -> 153 with BOM, CRLF, comments, custom swap-x64=1, memory-auto=1, per-game section
let eUp = makeEnv("upgrade152to153")
defer {{ try? fm.removeItem(at: eUp.root) }}
let bomCRLF = "\\u{{FEFF}}# user header\\r\\npool = 1152\\r\\nswap-mb = 4096\\r\\ndonor-pool-mb = 6144\\r\\nswap-x64 = 1\\r\\nmemory-auto = 1\\r\\n[game.730]\\r\\nenv.MADEIRA_CS2_DIAG = 1\\r\\n"
try! bomCRLF.write(to: eUp.cfg, atomically: true, encoding: .utf8)
try! "152".write(to: eUp.support.appendingPathComponent("settings-defaults-through"), atomically: true, encoding: .utf8)
let sUp = SettingsFile(eUp.cfg)
try! sUp.install(build: "153", support: eUp.support, defaults: MadeiraConfig.defaults(steam: ""), legacy: [:])
let upData = try! Data(contentsOf: eUp.cfg)
let upText = String(decoding: upData, as: UTF8.self)
check(upData.starts(with: Data([0xEF, 0xBB, 0xBF])) && upText.contains("# user header\\r\\n") && upText.contains("steam-launcher-swap = 1\\r\\n"),
      "BOM, CRLF, and user comments preserved")
check(sUp.values("global")["steam-launcher-swap"] == "1", "152->153 adds steam-launcher-swap = 1")
check(sUp.values("global")["swap-x64"] == "1", "152->153 preserves explicit swap-x64 = 1")
check(sUp.values("global")["memory-auto"] == "1", "152->153 preserves memory-auto = 1")
check(sUp.values("game.730")["env.MADEIRA_CS2_DIAG"] == "1", "152->153 preserves per-game section")

// 2c. Idempotency: repeated install at 153 does not rewrite file or duplicate key
let bytesBefore = try! Data(contentsOf: eUp.cfg)
let inoBefore = (try! fm.attributesOfItem(atPath: eUp.cfg.path)[.systemFileNumber] as? NSNumber)?.uint64Value
try! sUp.install(build: "153", support: eUp.support, defaults: MadeiraConfig.defaults(steam: ""), legacy: [:])
let bytesAfter = try! Data(contentsOf: eUp.cfg)
let inoAfter = (try! fm.attributesOfItem(atPath: eUp.cfg.path)[.systemFileNumber] as? NSNumber)?.uint64Value
check(bytesBefore == bytesAfter && inoBefore == inoAfter, "repeated Build 153 install is byte/inode idempotent")

// 2d. Respects explicit user disable (0) and commented-out assignment
let eOptOut = makeEnv("optout")
defer {{ try? fm.removeItem(at: eOptOut.root) }}
try! "swap-mb = 4096\\nsteam-launcher-swap = 0\\nsteam-launcher-swap-min-mb = 4\\n".write(to: eOptOut.cfg, atomically: true, encoding: .utf8)
try! "152".write(to: eOptOut.support.appendingPathComponent("settings-defaults-through"), atomically: true, encoding: .utf8)
let sOptOut = SettingsFile(eOptOut.cfg)
try! sOptOut.install(build: "153", support: eOptOut.support, defaults: MadeiraConfig.defaults(steam: ""), legacy: [:])
check(sOptOut.values("global")["steam-launcher-swap"] == "0", "explicit steam-launcher-swap = 0 preserved on upgrade")
check(sOptOut.values("global")["steam-launcher-swap-min-mb"] == "4", "custom steam-launcher-swap-min-mb preserved")

let eComment = makeEnv("commented")
defer {{ try? fm.removeItem(at: eComment.root) }}
let commentText = "swap-mb = 4096\\n# steam-launcher-swap = 0\\n"
try! commentText.write(to: eComment.cfg, atomically: true, encoding: .utf8)
try! "152".write(to: eComment.support.appendingPathComponent("settings-defaults-through"), atomically: true, encoding: .utf8)
let sComment = SettingsFile(eComment.cfg)
try! sComment.install(build: "153", support: eComment.support, defaults: MadeiraConfig.defaults(steam: ""), legacy: [:])
check((try! String(contentsOf: eComment.cfg, encoding: .utf8)) == commentText, "commented assignment respected without rewrite")

// 2e. Rollback to 0 via update & downgrade/re-upgrade stays deleted
check(sUp.update("global", [("steam-launcher-swap", "0")]), "rollback write succeeds")
check(sUp.values("global")["steam-launcher-swap"] == "0", "rollback sets steam-launcher-swap = 0")
check(sUp.update("global", [("steam-launcher-swap", nil)]), "delete key succeeds")
try! sUp.install(build: "152", support: eUp.support, defaults: MadeiraConfig.defaults(steam: ""), legacy: [:])
try! sUp.install(build: "153", support: eUp.support, defaults: MadeiraConfig.defaults(steam: ""), legacy: [:])
check(sUp.values("global")["steam-launcher-swap"] == nil, "downgrade+re-upgrade respects settings-defaults-through and does not re-inject")

print("PASS: Group C production Swift routing matrix & Build 152->153 migration/idempotency/rollback")
'''
    with tempfile.TemporaryDirectory(prefix="mdeck153-groupc-") as td:
        td_path = Path(td)
        main_swift = td_path / "main.swift"
        exe = td_path / "test_c"
        main_swift.write_text(swift_driver)
        run_cmd(["swiftc", str(ROOT / "app/Madeira/MadeiraConfig.swift"), str(main_swift), "-o", str(exe)])
        r = run_cmd([str(exe)])
        print(r.stdout.strip())

    # 3. Source wiring assertions
    cv = (ROOT / "app/Madeira/ContentView.swift").read_text()
    lib = (ROOT / "app/Madeira/Library.swift").read_text()
    bridge = (ROOT / "app/Madeira/WineProcessBridge.m").read_text()
    loader = (ROOT / "build/ntdll-unix/loader_ios.c").read_text()
    server = (ROOT / "build/ntdll-unix/server_ios.c").read_text()
    proc = (ROOT / "build/ntdll-unix/process_ios.c").read_text()
    assert "SteamClient.launcherSwapSession(for: profile)" in cv
    assert "wine_steam_launcher_session_configure(1, steamSwap.appID, steamSwap.clientWindowsDir)" in cv
    assert cv.count("wine_steam_launcher_session_clear()") >= 5
    assert "wine_steam_launcher_session_clear()" in lib
    assert "madeira_mem_policy_set_steam_launcher_session" in bridge
    assert bridge.count("wine_steam_launcher_session_clear()") >= 4
    assert loader.count("madeira_mem_policy_register_process_utf16(") >= 2
    assert "madeira_mem_policy_unregister_process(" in loader
    assert server.count("madeira_mem_policy_unregister_process(") >= 2
    assert proc.count("madeira_mem_policy_unregister_process(") >= 2
    print("PASS: Group C source wiring verified across Swift, Bridge, loader, server, and process")


if __name__ == "__main__":
    test_group_a_policy()
    test_group_b_real_virtual_swap_core()
    test_group_c_swift_routing_and_migration()
    print("check-steam-launcher-swap: PASS")
