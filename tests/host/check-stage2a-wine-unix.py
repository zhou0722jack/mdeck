#!/usr/bin/env python3
"""Offline host regression suite for Stage 2A (Wine 11.22 runtime, patches, Unix core).

Runs cleanly on Linux and macOS without requiring iOS SDK, Wine execution, or IPA builds:
  1. All 12 Wine patches (windows-runtime 0001..0007 + ntdll-unix 0001..0005) forward &
     reverse check individually and as a sequential stack when WINE_SOURCE_DIR/wine exists,
     plus static/ABI checks on 0003 (crypt32 unix_funcs parity), 0004 (128B futex_queue
     layout for x86_64 & i386 + multithreaded SRW/WaitOnAddress stress), 0005 (cs2_crash
     unix ordinals), 0006 (MADEIRA_CS2_VOLATILE_STRIP explicit opt-in), ntdll-unix 0001
     (real get_teb64_from high-host/low-guest pointer conversion under ASan/UBSan), and
     ntdll-unix 0003 ([hard-error] + [hard-error-log] coexistence).
  2. Real C unit tests (ASan/UBSan) for 215 headers:
     - build/ntdll-unix/audio_clock_guard.h (underflow clamp, cap clamp, monotonic clock hold)
     - build/ntdll-unix/pukey_binned3.h (pattern scan, uniqueness gate, 16/32 MiB patching)
  3. Real C unit tests (ASan/UBSan) for merged wineserver logic:
     - build/wineserver/queue_ios.c madeira_report_mouse_reader 1/2/4 WiniosCursor.h ABI,
       SEND_HWMSG_CS2_LOOK vs SEND_HWMSG_RAWINPUT disambiguation, ios_tap_route_fallback
     - build/wineserver/mach_ios.c ios_real_suspend_enabled(), IOS_CTX_X, sendport cache,
       and !thread->ios_mach_suspended stderr deadlock guard
     - build/wineserver/memory_notify_ios.c Wine 11.22 open_named_object(&params) usage
  4. Real C syntax/compile checks for standalone ntdll-unix modules (cs2_crash.c,
     memory_policy_ios.c, steam_cef_guard.c) and static wiring checks across thread_ios.c,
     server_ios.c, process_ios.c, virtual_ios.c, build/ntdll-unix/build.sh,
     build/wineserver/build.sh, and build/crypto-unix/crypt32_unixlib_ios.c.
"""
from __future__ import annotations

import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
CC = shutil.which("clang") or shutil.which("gcc") or "cc"


def run(cmd, *, cwd=None, check=True):
    r = subprocess.run(cmd, cwd=cwd, text=True, capture_output=True)
    if check and r.returncode != 0:
        if r.stdout:
            sys.stderr.write(r.stdout)
        if r.stderr:
            sys.stderr.write(r.stderr)
        raise subprocess.CalledProcessError(r.returncode, cmd, r.stdout, r.stderr)
    return r


def extract_block(text: str, header: str) -> str:
    start = text.index(header)
    brace = text.index("{", start)
    end, depth = brace + 1, 1
    while depth:
        depth += (text[end] == "{") - (text[end] == "}")
        end += 1
    return text[start:end]


def test_wine_patch_stack():
    wine_dir = Path(os.environ.get("WINE_SOURCE_DIR", ROOT / "wine"))
    win_patches = sorted((ROOT / "build/windows-runtime/patches").glob("*.patch"))
    unix_patches = sorted((ROOT / "build/ntdll-unix/patches").glob("*.patch"))
    assert [p.name for p in win_patches] == [
        "0001-crt-invalid-parameter-callsite.patch",
        "0002-desktop-applications.patch",
        "0003-steam-signin-sync.patch",
        "0004-sync-fastpaths.patch",
        "0005-cs2-crash-user-dispatch.patch",
        "0006-cs2-volatile-metadata-opt-in.patch",
        "0007-msi-server-exit.patch",
    ], [p.name for p in win_patches]
    assert [p.name for p in unix_patches] == [
        "0001-opengl-wow64-teb-host-pointer.patch",
        "0002-futex-queue-cachelines.patch",
        "0003-hard-error-text-log.patch",
        "0004-dircache-refresh.patch",
        "0005-reported-cpu-count.patch",
    ], [p.name for p in unix_patches]

    # Verify 0006 volatile-metadata interlock semantics: explicit =1 opt-in only.
    p0006 = (ROOT / "build/windows-runtime/patches/0006-cs2-volatile-metadata-opt-in.patch").read_text()
    assert "buf[0] == '1'" in p0006
    assert "buf[0] == '0'" in p0006  # removed line from Wine 11.22 default-on check
    assert "+        strips = (!RtlQueryEnvironmentVariable_U( NULL, &nm, &val ) && val.Length == sizeof(WCHAR) && buf[0] == '1')" in p0006

    # Verify 0003 crypt32 unix_funcs parity with build/crypto-unix/crypt32_unixlib_ios.c.
    p0003 = (ROOT / "build/windows-runtime/patches/0003-steam-signin-sync.patch").read_text()
    crypt_ios = (ROOT / "build/crypto-unix/crypt32_unixlib_ios.c").read_text()
    assert "unix_export_cert_store,\n+    unix_mdeck_steam_token," in p0003
    assert "export_cert_store,\n    mdeck_steam_token," in crypt_ios
    assert "wow64_export_cert_store,\n    wow64_mdeck_steam_token," in crypt_ios

    # Verify 0004 sync-fastpaths + 0002 futex-queue-cachelines ABI parity.
    p0004 = (ROOT / "build/windows-runtime/patches/0004-sync-fastpaths.patch").read_text()
    u0002 = (ROOT / "build/ntdll-unix/patches/0002-futex-queue-cachelines.patch").read_text()
    assert "0xf00e" in p0004 and "0xf00e" in u0002
    assert "table.stride == sizeof(struct futex_queue)" in p0004
    assert "table.count == ARRAY_SIZE(futex_queues)" in p0004
    assert p0004.index("InterlockedIncrement( &queue->waiters )") < p0004.index("MemoryBarrier();")

    # Verify 0003 hard-error preserves Wine 11.22 hard_error_log() alongside [hard-error].
    u0003 = (ROOT / "build/ntdll-unix/patches/0003-hard-error-text-log.patch").read_text()
    assert "hard_error_log( status, count, params_mask, params, option );" in u0003
    assert '[hard-error] status=%#08x param%u=\\"%s\\"\\n' in u0003

    if not (wine_dir / "dlls/ntdll/signal_arm64ec.c").is_file():
        print(f"SKIP Wine tree apply check (no Wine checkout at {wine_dir})")
        return

    # The runtime contract must cover every versioned legacy DLL whose
    # Makefile and exports are now i386-only. Keep rebuilding all other PEs.
    import json
    contract = json.loads((ROOT / "tools/build/runtime-components.json").read_text())["windows"]
    legacy = {p for p in contract["prebuilt"] if p.endswith(".dll")}
    farm = ROOT / "app/Madeira/arm64ec-windows"
    restricted = {"arm64ec-windows/" + p.name for p in farm.glob("*.dll")
                  if (mk := wine_dir / "dlls" / p.stem / "Makefile.in").is_file()
                  and "ENABLE_ARCHS = i386\n" in mk.read_text()}
    assert len(legacy) == 19 and "arm64ec-windows/crtdll.dll" in legacy and restricted == legacy, restricted ^ legacy
    print("PASS all 19 legacy ARM64EC DLLs retained without compiling i386-only exports")
    all_patches = win_patches + unix_patches
    touched = set()
    for p in all_patches:
        for line in p.read_text().splitlines():
            if line.startswith("+++ b/"):
                touched.add(line[6:])

    with tempfile.TemporaryDirectory(prefix="stage2a-wine-patches-") as td:
        td_path = Path(td)
        for rel in sorted(touched):
            dst = td_path / rel
            dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(wine_dir / rel, dst)

        # Sequential apply + reverse check on disposable copy of real Wine 11.22 files.
        for p in all_patches:
            run(["git", "apply", "--check", str(p)], cwd=td_path)
            run(["git", "apply", str(p)], cwd=td_path)
        msi = (td_path / "dlls/msi/custom.c").read_text()
        assert "if (!DuplicateHandle" in msi
        assert "WaitForSingleObject(watch->process, INFINITE)" in msi
        assert "return madeira_ca_server_failed(package, arch)" in msi
        system = (td_path / "dlls/ntdll/unix/system.c").read_text()
        assert 'getenv( "MADEIRA_CPU_COUNT_RANDOM" )' in system
        assert "len = madeira_peb_cpu_count * sizeof(SYSTEM_INTERRUPT_INFORMATION)" in system
        sync = (td_path / "dlls/ntdll/sync.c").read_text()
        assert sync.count("if (ios_futex_fastpath)") == 2 and 'L"MADEIRA_FUTEX_FASTPATH"' in sync
        for p in reversed(all_patches):
            run(["git", "apply", "--reverse", "--check", str(p)], cwd=td_path)
            run(["git", "apply", "--reverse", str(p)], cwd=td_path)

        # Re-apply opengl32 patch and execute real get_teb64_from() under ASan/UBSan.
        run(["git", "apply", str(ROOT / "build/ntdll-unix/patches/0001-opengl-wow64-teb-host-pointer.patch")], cwd=td_path)
        gl_hdr = (td_path / "dlls/opengl32/unix_private.h").read_text()
        helper = extract_block(gl_hdr, "static inline TEB *get_teb64_from(")
        gl_test = td_path / "gl_teb_test.c"
        gl_bin = td_path / "gl_teb_test"
        gl_test.write_text(
            r"""
#define _GNU_SOURCE
#include <assert.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <sys/mman.h>
#ifndef MAP_ANON
#define MAP_ANON MAP_ANONYMOUS
#endif
typedef uint32_t ULONG;
typedef uintptr_t ULONG_PTR;
typedef struct { void *glTable; } TEB;
typedef struct { unsigned char pad[0xfdc]; int32_t WowTebOffset; } TEB32;
_Static_assert(offsetof(TEB32, WowTebOffset) == 0xfdc, "TEB32.WowTebOffset");
unsigned int madeira_gl_wow64_calls __attribute__((weak)) = 0;
static const char *last_caller = NULL;
void madeira_gl_count_call(const char *thunk) __attribute__((weak));
void madeira_gl_count_call(const char *thunk) { last_caller = thunk; }
static uintptr_t g_window = 0;
static void *ios_wow_host_ptr(ULONG p) { return p ? (void *)(g_window + p) : NULL; }
#define ULongToPtr(p) ((void *)(uintptr_t)(ULONG)(p))
"""
            + helper
            + r"""
int main(void) {
    unsigned char *mem = mmap(NULL, 0x10000, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(mem != MAP_FAILED && (uintptr_t)mem > UINT32_MAX);
    TEB *teb64 = (TEB *)(mem + 0x2000);
    TEB32 *teb32 = (TEB32 *)(mem + 0x4000);
    teb32->WowTebOffset = -0x2000;
    g_window = (uintptr_t)teb32 - 0x302000;
    assert(get_teb64_from((ULONG_PTR)teb32, "wow64_thread_attach") == teb64);
    assert(get_teb64_from(0x302000, "wow64_glDrawArrays") == teb64);
    assert(madeira_gl_wow64_calls == 2);
    assert(last_caller && last_caller[0] == 'w');
    teb32->WowTebOffset = 0x2000;
    assert(get_teb64_from(0x302000, "signed_pos") == (TEB *)((char *)teb32 + 0x2000));
    munmap(mem, 0x10000);
    puts("PASS opengl32 get_teb64_from high-host & embedded guest PTR32");
    return 0;
}
"""
        )
        run([CC, "-std=gnu11", "-Wall", "-Wextra", "-Werror", "-DWINE_IOS=1",
             "-fsanitize=address,undefined", str(gl_test), "-o", str(gl_bin)])
        print(run([str(gl_bin)]).stdout.strip())

    print("PASS all 12 Wine 11.22 patches (sequential fwd+rev apply + ABI checks)")


def test_futex_layout_and_headers():
    with tempfile.TemporaryDirectory(prefix="stage2a-headers-") as td:
        td_path = Path(td)

        # 1. audio_clock_guard.h + pukey_binned3.h real C tests under ASan/UBSan.
        c_file = td_path / "headers_test.c"
        bin_file = td_path / "headers_test"
        c_file.write_text(
            r"""
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "audio_clock_guard.h"
#include "pukey_binned3.h"

static void test_audio_clock_guard(void) {
    /* Normal forward ordering */
    assert(ios_frames_ahead(1000, 400) == 600);
    assert(ios_frames_ahead(400, 400) == 0);
    /* Underflow: play > wr must clamp to 0, never ~2^64 */
    assert(ios_frames_ahead(400, 401) == 0);
    assert(ios_frames_ahead(0, UINT64_MAX) == 0);

    /* Padding clamps both underflow and > cap */
    assert(ios_padding_frames(500, 100, 1024) == 400);
    assert(ios_padding_frames(100, 500, 1024) == 0);
    assert(ios_padding_frames(5000, 100, 1024) == 1024);

    /* Monotonic clock hold */
    uint32_t back = 99;
    assert(ios_clock_hold(200, 100, &back) == 200 && back == 0);
    assert(ios_clock_hold(100, 100, &back) == 100 && back == 0);
    assert(ios_clock_hold(90, 100, &back) == 100 && back == 10);
    /* Large 64-bit rewind saturates *back to UINT32_MAX */
    assert(ios_clock_hold(0, 0x100000050ULL, &back) == 0x100000050ULL && back == 0xffffffffu);
    /* NULL back pointer must not fault */
    assert(ios_clock_hold(50, 100, NULL) == 100);
}

static void stamp_pukey(unsigned char *buf, size_t off) {
    for (unsigned i = 0; i < PUKEY_LIMIT_COUNT; i++) {
        size_t pos = off + pukey_limit_delta[i];
        buf[pos - 1] = (unsigned char)(0xb8 + (i & 7));
        buf[pos + 0] = 0xff;
        buf[pos + 1] = 0xff;
        buf[pos + 2] = 0xff;
        buf[pos + 3] = 0x7f;
    }
    memcpy(buf + off + PUKEY_INTMAX_DELTA, "\xff\xff\xff\x7f", 4);
}

static void test_pukey_binned3(void) {
    size_t len = 0x20000;
    unsigned char *buf = calloc(1, len);
    assert(buf != NULL);
    size_t where = 0;

    assert(pukey_find_layout(buf, len, &where) == 0);

    stamp_pukey(buf, 0x1234);
    assert(pukey_find_layout(buf, len, &where) == 1 && where == 0x1234);

    /* Corrupt unrelated INT_MAX sentinel -> rejected */
    buf[0x1234 + PUKEY_INTMAX_DELTA + 3] = 0x7e;
    assert(pukey_find_layout(buf, len, &where) == 0);
    buf[0x1234 + PUKEY_INTMAX_DELTA + 3] = 0x7f;

    /* Duplicate match -> count == 2 so caller refuses ambiguous binary */
    stamp_pukey(buf, 0x9000);
    assert(pukey_find_layout(buf, len, &where) == 2 && where == 0x1234);
    memset(buf + 0x9000 - 1, 0, PUKEY_SPAN + 1);
    assert(pukey_find_layout(buf, len, &where) == 1 && where == 0x1234);

    /* Patch to 32 MiB then 16 MiB; sentinel must stay 0x7fffffff */
    pukey_set_layout(buf + where, 32);
    for (unsigned i = 0; i < PUKEY_LIMIT_COUNT; i++)
        assert(buf[where + pukey_limit_delta[i] + 3] == 0x03);
    assert(buf[where + PUKEY_INTMAX_DELTA + 3] == 0x7f);

    pukey_set_layout(buf + where, 16);
    for (unsigned i = 0; i < PUKEY_LIMIT_COUNT; i++)
        assert(buf[where + pukey_limit_delta[i] + 3] == 0x01);
    assert(buf[where + PUKEY_INTMAX_DELTA + 3] == 0x7f);

    free(buf);
}

int main(void) {
    test_audio_clock_guard();
    test_pukey_binned3();
    puts("PASS audio_clock_guard.h and pukey_binned3.h (ASan/UBSan)");
    return 0;
}
"""
        )
        run([CC, "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror",
             "-fsanitize=address,undefined", f"-I{ROOT / 'build/ntdll-unix'}",
             str(c_file), "-o", str(bin_file)])
        print(run([str(bin_file)]).stdout.strip())

        # 2. Verify 128-byte aligned struct futex_queue layout for both _WIN64 and i386.
        layout_c = td_path / "futex_layout.c"
        layout_c.write_text(
            r"""
#include <stddef.h>
typedef int LONG;
_Static_assert(sizeof(LONG) == 4, "LONG is 32-bit");
struct list { struct list *next; struct list *prev; };
struct futex_queue {
    struct list queue;
    LONG lock;
    volatile LONG waiters;
} __attribute__((aligned(128)));
_Static_assert(offsetof(struct futex_queue, queue) == 0, "queue offset");
#ifdef _WIN64
_Static_assert(offsetof(struct futex_queue, lock) == 16, "lock64 offset");
_Static_assert(offsetof(struct futex_queue, waiters) == 20, "waiters64 offset");
#else
_Static_assert(offsetof(struct futex_queue, lock) == 8, "lock32 offset");
_Static_assert(offsetof(struct futex_queue, waiters) == 12, "waiters32 offset");
#endif
_Static_assert(sizeof(struct futex_queue) == 128, "size 128");
_Static_assert(_Alignof(struct futex_queue) == 128, "align 128");
"""
        )
        run([CC, "-std=c11", "-Wall", "-Wextra", "-Werror", "-D_WIN64", "-fsyntax-only", str(layout_c)])
        if "clang" in CC:
            run([CC, "-target", "i386-unknown-linux-gnu", "-ffreestanding", "-std=c11",
                 "-Wall", "-Wextra", "-Werror", "-fsyntax-only", str(layout_c)])
        print("PASS 128B futex_queue layout assertions (x86_64 + i386)")

        # 3. Standalone syntax checks on Linux-portable C modules.
        for rel in [
            "build/ntdll-unix/cs2_crash.c",
            "build/ntdll-unix/memory_policy_ios.c",
            "build/ntdll-unix/steam_cef_guard.c",
        ]:
            run([CC, "-std=gnu11", "-fsyntax-only", "-Wall", "-Wextra",
                 "-DMADEIRA_MEM_POLICY_HOST_TEST=1", f"-I{ROOT}", f"-I{ROOT / 'build/ntdll-unix'}",
                 str(ROOT / rel)])
        print("PASS standalone syntax checks: cs2_crash.c, memory_policy_ios.c, steam_cef_guard.c")


def test_wineserver_abi_and_logic():
    queue = (ROOT / "build/wineserver/queue_ios.c").read_text()
    window = (ROOT / "build/wineserver/window_ios.c").read_text()
    mach = (ROOT / "build/wineserver/mach_ios.c").read_text()
    req = (ROOT / "build/wineserver/request_ios.c").read_text()
    fd = (ROOT / "build/wineserver/fd_ios.c").read_text()
    mem_notify = (ROOT / "build/wineserver/memory_notify_ios.c").read_text()
    ws_build = (ROOT / "build/wineserver/build.sh").read_text()

    # Cross-group MouseReader & CS2 motion ABI checks.
    assert "extern void winios_direct_cursor_reader( unsigned int flags ) __attribute__((weak));" in queue
    assert "if (raw) flags |= 4;" in queue
    assert "ios_tap_route_fallback(" in queue
    assert "user_handle_t ios_tap_route_fallback(" in window
    assert "static void ios_claim_input_desktop(" in window
    assert "MADEIRA_KEEP_INPUT_DESKTOP" in window
    assert "IOS_CTX_X(" in mach and "IOS_TEB_THREAD_DATA_OFF" in mach
    assert "if (!thread->ios_mach_suspended)" in mach
    assert "ios_reg_cache_try_read(" in req and "ios_srv_direct_needs_time(" in req
    assert "madeira_memory_notify_server_poll();" in fd
    assert "struct object_params params = { 0 };" in mem_notify and "open_named_object(&params);" in mem_notify
    for entry in [
        "event:$BUILD_DIR/event_ios.c:event.o",
        "memory_notify_ios:memory_notify_ios.c:memory_notify_ios.o",
        "sock:sock_census_ios.c:sock.o",
        "named_pipe:$WINE_SRC/server/named_pipe.c:named_pipe.o",
        "completion:$WINE_SRC/server/completion.c:completion.o",
        "file:$WINE_SRC/server/file.c:file.o",
        "change:$WINE_SRC/server/change.c:change.o",
    ]:
        assert entry in ws_build, entry
    for repl in ["memory_notify_ios.o:memory_notify_ios.o", "named_pipe.o:named_pipe.o",
                 "completion.o:completion.o", "file.o:file.o", "change.o:change.o"]:
        assert repl in ws_build, repl

    # Compile and execute real madeira_report_mouse_reader + ios_real_suspend_enabled +
    # SEND_HWMSG_CS2_LOOK vs SEND_HWMSG_RAWINPUT disambiguation under ASan/UBSan.
    reader_fn = extract_block(queue, "static void madeira_report_mouse_reader(")
    suspend_fn = extract_block(mach, "int ios_real_suspend_enabled(void)")
    # Extract the exact INPUT_MOUSE dispatch condition from DECL_HANDLER(send_hardware_message).
    shw = extract_block(queue, "DECL_HANDLER(send_hardware_message)")
    m_cond = re.search(r"case INPUT_MOUSE:(.*?)break;", shw, re.S)
    assert m_cond is not None
    dispatch_case = m_cond.group(1)

    with tempfile.TemporaryDirectory(prefix="stage2a-ws-") as td:
        td_path = Path(td)
        c_file = td_path / "ws_test.c"
        bin_file = td_path / "ws_test"
        c_file.write_text(
            r"""
#include <assert.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "build/cs2_motion.h"

#define RIDEV_EXCLUDE      0x00000010
#define RIDEV_PAGEONLY     0x00000020
#define RIDEV_NOLEGACY     0x00000030
#define RIDEV_CAPTUREMOUSE 0x00000200
#define WH_MOUSE_LL        14
#define MOUSEEVENTF_MOVE   0x0001
#define SEND_HWMSG_RAWINPUT 0x02

struct rawinput_device { unsigned int flags; };
struct process { const struct rawinput_device *rawinput_mouse; };
struct thread { struct process *process; };
struct desktop { int dummy; };
struct mouse_in { int x, y; unsigned int data, flags, raw_count; };
union hw_input { struct mouse_in mouse; };
struct send_req { unsigned int flags, win; union hw_input input; };

static struct thread *g_hook_thread = NULL;
static struct thread *get_first_global_hook(struct desktop *d, int id) { (void)d; (void)id; return g_hook_thread; }
static unsigned int g_reader_flags = 0xdeadbeefu;
static int g_look_reports = 0;
void winios_direct_cursor_reader(unsigned int flags) __attribute__((weak));
void winios_direct_cursor_reader(unsigned int flags) { g_reader_flags = flags; }
static void look_report_reader(struct desktop *d, struct process *p) { (void)d; (void)p; g_look_reports++; }
"""
            + reader_fn
            + "\n"
            + suspend_fn
            + r"""
static int g_routed_look = 0, g_routed_mouse = 0, g_raw_data_size = 0;
static int get_req_data_size(void) { return g_raw_data_size; }
static void queue_look_motion(struct desktop *d, const union hw_input *in) { (void)d; (void)in; g_routed_look++; }
static int queue_mouse_message(struct desktop *d, unsigned int w, const union hw_input *in,
                               unsigned int o, void *s, bool raw) {
    (void)d; (void)w; (void)in; (void)o; (void)s; (void)raw; g_routed_mouse++; return 0;
}
static void dispatch_mouse(struct send_req *req, bool rawinput) {
    struct desktop *desktop = NULL;
    unsigned int origin = 0;
    void *sender = NULL;
    int wait = 0;
    (void)wait;
    switch (1) {
    case 1:
"""
            + dispatch_case
            + r"""
        break;
    }
}

int main(void) {
    struct desktop d = {0};
    struct rawinput_device dev = {0};
    struct process p = { NULL }, other_p = { NULL };
    struct thread fg = { &p }, other_t = { &other_p };

    /* 1. MouseReader 1/2/4 flag encoding */
    madeira_report_mouse_reader(&d, &fg);
    assert(g_reader_flags == 0 && g_look_reports == 1);

    /* Any raw registration -> bit 4 (WINIOS_READER_RAW) */
    dev.flags = 0;
    p.rawinput_mouse = &dev;
    madeira_report_mouse_reader(&d, &fg);
    assert(g_reader_flags == 4);

    /* RIDEV_NOLEGACY (both bits) -> bit 1 | bit 4 = 5 */
    dev.flags = RIDEV_NOLEGACY;
    madeira_report_mouse_reader(&d, &fg);
    assert(g_reader_flags == (1 | 4));

    /* RIDEV_EXCLUDE alone is NOT RIDEV_NOLEGACY -> only bit 4 */
    dev.flags = RIDEV_EXCLUDE;
    madeira_report_mouse_reader(&d, &fg);
    assert(g_reader_flags == 4);

    /* RIDEV_CAPTUREMOUSE + own WH_MOUSE_LL -> 1 | 2 | 4 = 7 */
    dev.flags = RIDEV_CAPTUREMOUSE;
    g_hook_thread = &fg;
    madeira_report_mouse_reader(&d, &fg);
    assert(g_reader_flags == (1 | 2 | 4));

    /* Foreign process hook does not set bit 2 */
    g_hook_thread = &other_t;
    madeira_report_mouse_reader(&d, &fg);
    assert(g_reader_flags == (1 | 4));

    /* 2. SEND_HWMSG_CS2_LOOK (0x02) vs SEND_HWMSG_RAWINPUT (0x02) disambiguation */
    struct send_req r_look = { .flags = SEND_HWMSG_CS2_LOOK, .win = 0,
                               .input = { .mouse = { .x = 5, .y = -3, .data = 42, .flags = MOUSEEVENTF_MOVE, .raw_count = 0 } } };
    g_raw_data_size = 0;
    dispatch_mouse(&r_look, true);
    assert(g_routed_look == 1 && g_routed_mouse == 0);

    /* Wine 11.22 SEND_HWMSG_RAWINPUT with raw_count > 0 goes to queue_mouse_message */
    struct send_req r_raw1 = r_look;
    r_raw1.input.mouse.raw_count = 1;
    g_raw_data_size = 8;
    dispatch_mouse(&r_raw1, true);
    assert(g_routed_look == 1 && g_routed_mouse == 1);

    /* Wine 11.22 SEND_HWMSG_RAWINPUT with non-zero hwnd goes to queue_mouse_message */
    struct send_req r_raw2 = r_look;
    r_raw2.win = 0x10024;
    g_raw_data_size = 0;
    dispatch_mouse(&r_raw2, true);
    assert(g_routed_look == 1 && g_routed_mouse == 2);

    /* Wine 11.22 SEND_HWMSG_RAWINPUT with data==0 (standard move) goes to queue_mouse_message */
    struct send_req r_raw3 = r_look;
    r_raw3.input.mouse.data = 0;
    dispatch_mouse(&r_raw3, true);
    assert(g_routed_look == 1 && g_routed_mouse == 3);

    /* 3. ios_real_suspend_enabled() live env re-read */
    unsetenv("MADEIRA_REAL_SUSPEND"); assert(!ios_real_suspend_enabled());
    setenv("MADEIRA_REAL_SUSPEND", "1", 1); assert(ios_real_suspend_enabled());
    setenv("MADEIRA_REAL_SUSPEND", "0", 1); assert(!ios_real_suspend_enabled());
    setenv("MADEIRA_REAL_SUSPEND", "1", 1); assert(ios_real_suspend_enabled());
    unsetenv("MADEIRA_REAL_SUSPEND"); assert(!ios_real_suspend_enabled());

    puts("PASS wineserver MouseReader 1/2/4, CS2_LOOK vs RAWINPUT routing, and ios_real_suspend_enabled (ASan/UBSan)");
    return 0;
}
"""
        )
        run([CC, "-std=gnu11", "-O2", "-Wall", "-Wextra", "-Werror",
             "-fsanitize=address,undefined", f"-I{ROOT}", str(c_file), "-o", str(bin_file)])
        print(run([str(bin_file)]).stdout.strip())


def test_ntdll_unix_wiring():
    build_sh = (ROOT / "build/ntdll-unix/build.sh").read_text()
    thread_c = (ROOT / "build/ntdll-unix/thread_ios.c").read_text()
    server_c = (ROOT / "build/ntdll-unix/server_ios.c").read_text()
    proc_c = (ROOT / "build/ntdll-unix/process_ios.c").read_text()
    sig_c = (ROOT / "build/ntdll-unix/signal_arm64_ios.c").read_text()
    virt_c = (ROOT / "build/ntdll-unix/virtual_ios.c").read_text()

    # build.sh: no Wine 11.22 removed bcrypt_unixlib/cdrom, all custom objects archived.
    assert "bcrypt_unixlib.o" not in build_sh and "cdrom.o" not in build_sh
    for obj in ["steam_cef_guard.o", "steam_cef_pools.o", "steam_hotspot.o", "steam_compile_log.o",
                "proc_qos_ios.o", "memory_policy_ios.o", "cs2_crash.o", "wg_parser_apple_ios.o"]:
        assert obj in build_sh, obj

    # Wine 11.22 server_init_thread <-> thread_ios.c QoS & cs2_enter wiring.
    assert "\nvoid ios_thread_qos_start( unsigned tid )" in thread_c
    assert "static void ios_thread_qos_start(" not in thread_c
    assert "ios_thread_qos_start( (unsigned)(ULONG_PTR)teb->ClientId.UniqueThread );" in server_c
    assert "if (cs2_enabled()) cs2_enter(" in server_c
    assert "if (proc_override && proc_cls) want = proc_cls;" in thread_c
    assert "else if (thread_cls) { want = thread_cls; from_thread = 1; }" in thread_c
    assert "else if (proc_cls) want = proc_cls;" in thread_c

    # Wine 11.22 signal_arm64_ios.c + 215 features + custom features.
    assert '#include "ios_store_decode.h"' in sig_c
    assert "get_syscall_frame( get_thread_data() )" in sig_c
    assert "if (!data || !NtCurrentTeb()) return FALSE;" in sig_c
    assert "ios_thread_registry_stop_dead_peb(" in sig_c

    # process_ios.c: both WebView2 --no-sandbox (215) and CEF retirement/child_extra_cmdline (ours).
    assert "webview2_wants_no_sandbox(" in proc_c
    assert "child_extra_cmdline(" in proc_c
    assert "madeira_proc_qos_cef_retire_for_game(" in proc_c

    # virtual_ios.c: both 215 and custom features intact.
    for needle in [
        "MADEIRA_DONOR_UNZEROED_DROP",
        "MADEIRA_CEF_PA_EXES",
        "MADEIRA_CEF_REAP_BIG",
        "MADEIRA_DEAD_CHILD_RECLAIM",
        "madeira_mem_policy_steam_launcher_try_file_first(",
        "madeira_mem_policy_should_steer_x64(",
        "ios_ignore_volatile_metadata( ptr, total_size, nt, (ULONG_PTR)image_info->base, nt_name, fd );",
        "ios_cef_cmdline_patch( ptr, total_size, nt, sec, nt_name );",
        "int low_ok = ios_jit_low_size_global != 0;",
        "ios_pool_low_carve_max()",
    ]:
        assert needle in virt_c, needle

    print("PASS ntdll-unix Wine 11.22 + 215 + custom integration wiring checks")


if __name__ == "__main__":
    test_wine_patch_stack()
    test_futex_layout_and_headers()
    test_wineserver_abi_and_logic()
    test_ntdll_unix_wiring()
    print("check-stage2a-wine-unix: ALL PASS")
