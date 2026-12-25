#!/usr/bin/env python3
"""Vector registers in a cross-thread context (build/wineserver/mach_ios.c); no Wine runs.

The server's Mach capture read only ARM_THREAD_STATE64, so every cross-thread GetThreadContext
returned zeroed XMM registers. Persona 5 Royal reads another thread's floating-point context into
a CONTEXT inside its image and jumps to the XMM13 slot, and executed zeros. Checks that the syscall
frame offsets the capture reads match struct syscall_frame, that the syscall dispatcher saves every
vector register there, that the capture is gated by MADEIRA_CTX_FP and runs while the thread is
halted, and the switch itself: unset or 1 captures, 0 restores the zeroed registers, and the
madeira.cfg line wins over the environment.
"""
from pathlib import Path
import re, subprocess, tempfile

root = Path(__file__).resolve().parents[2]
src = (root / "build/wineserver/mach_ios.c").read_text()
sig = (root / "build/ntdll-unix/signal_arm64_ios.c").read_text()

def function(source, start):
    a = source.index(start); b = source.index("{", a); depth = 1; c = b + 1
    while depth:
        depth += (source[c] == "{") - (source[c] == "}"); c += 1
    return source[a:c]

offs = dict(re.findall(r"#define (IOS_SCF_\w+)\s+(0x[0-9a-f]+)\b", src))
frame = sig[sig.index("struct syscall_frame\n{"):]
frame = frame[:frame.index("};") + 2]
harness = r"""
#include <stddef.h>
#include <stdint.h>
typedef uint64_t ULONG64; typedef uint32_t ULONG;
typedef struct { uint64_t Low; int64_t High; } NEON128;
""" + frame + "\n"
for name, field in (("FP", "fp"), ("LR", "lr"), ("SP", "sp"), ("PC", "pc"), ("CPSR", "cpsr"),
                    ("FPCR", "fpcr"), ("FPSR", "fpsr"), ("V", "v")):
    harness += f"_Static_assert(offsetof(struct syscall_frame, {field}) == {offs['IOS_SCF_' + name]}, \"{name}\");\n"
harness += f"_Static_assert(sizeof(struct syscall_frame) == {offs['IOS_SCF_SIZE']}, \"SIZE\");\n"
harness += "int main(void) { return 0; }\n"
with tempfile.TemporaryDirectory() as t:
    c = Path(t) / "layout.c"; c.write_text(harness)
    subprocess.run(["cc", "-std=gnu11", "-Wall", str(c), "-o", str(Path(t) / "layout")], check=True)
print("PASS: the IOS_SCF offsets match struct syscall_frame, including fpcr, fpsr and v[32]")

dispatcher = sig[sig.index("__ASM_GLOBAL_FUNC( __wine_syscall_dispatcher,"):]
dispatcher = dispatcher[:dispatcher.index("__ASM_GLOBAL_FUNC(", 10)]
for q in range(0, 32, 2):
    assert re.search(rf'"stp q{q},\s+q{q + 1},\s+\[x10, #0x{0x130 + q * 16:x}\]', dispatcher), q
assert '"str w9, [x10, #0x128]' in dispatcher and '"str w9, [x10, #0x12c]' in dispatcher
print("PASS: the syscall dispatcher saves q0-q31, fpcr and fpsr where the capture reads them")

fill = function(src, "int ios_fill_thread_context(")
neon = fill.index("thread_get_state( port, ARM_NEON_STATE64")
assert fill.index("thread_suspend( port )") < fill.index("thread_get_state( port, ARM_THREAD_STATE64") < neon
assert neon < fill.index("f + IOS_SCF_V") < fill.rindex("thread_resume( port );")
halt = fill.index("thread_suspend( port )")
# Wine 11.22 has an explicit legacy-order opt-out. Audit the default safe
# path and check every exception to it separately, including both log sites.
mode = function(src, "static int ios_getctx_safe_window(void)")
assert "on = !(e && e[0] == '0' && !e[1]);" in mode
assert fill.index("safe = ios_getctx_safe_window();") < fill.index("if (safe)") < halt
before = function(fill[:halt], "if (safe)")
assert "fp_on = ios_ctx_fp_enabled();" in before
assert "frame_on = ios_ctx_frame_enabled();" in before
assert 'keep_on = ios_pending_persistent_hold == thread && ios_real_suspend_enabled() &&' in before
assert 'rs_flag_ok( thread, "capture" );' in before
assert "if (have_native && (fp_on >= 0 ? fp_on : ios_ctx_fp_enabled()))" in fill[:neon]
suspended = fill[halt:fill.rindex("thread_resume( port );")]
for legacy in ("fp_on >= 0 ? fp_on : ios_ctx_fp_enabled()",
               "frame_on >= 0 ? frame_on : ios_ctx_frame_enabled()",
               'keep_on >= 0 ? keep_on : (ios_pending_persistent_hold == thread && ios_real_suspend_enabled() &&\n'
               '         rs_flag_ok( thread, "capture" ))'):
    assert suspended.count(legacy) == 1, legacy
    suspended = suspended.replace(legacy, "cached")
assert "if ((cached) && !thread->ios_mach_suspended)" in suspended
for call in ("ios_ctx_fp_enabled", "ios_ctx_frame_enabled", "madeira_cfg_get", "getenv", "malloc", "free",
             "fprintf", "ios_real_suspend_enabled", "rs_flag_ok", "ios_log_ctx_frame", "ios_log_srv_getctx"):
    assert not re.search(rf"\b{call}\s*\(", suspended), call
# Audit the full helper chain reached while halted, not just direct calls.
for helper in ("static int ios_safe_read(", "static uint64_t ios_wow_syscall_frame(",
               "static unsigned int ios_wow_frame_seq(", "static uint64_t ios_wow_cpu_context(",
               "static void ios_wow_capture("):
    body = function(src, helper)
    for call in ("madeira_cfg_get", "getenv", "malloc", "free", "fprintf"):
        assert not re.search(rf"\b{call}\s*\(", body), (helper, call)
release = fill.rindex("mach_port_deallocate( mach_task_self(), port );")
logs = function(fill[release:], "if (!thread->ios_mach_suspended)")
for diagnostic in ("ios_log_ctx_frame(", "ios_log_srv_getctx(", "++n_sub", "++n_ctx"):
    assert diagnostic in logs and diagnostic not in fill[:release], diagnostic
assert 'if (log_sub && n_sub < 48)' in logs and 'if (n_ctx < 48)' in logs
assert 'log_sub = 1; sub_pc = mach_pc; sub_sp = sp;' in suspended
assert 'sub_frame = frame; sub_fpc = fpc; sub_fsp = fsp;' in suspended
assert 'n_sub++' not in fill and 'n_ctx++' not in fill
assert '"[ctx-frame]' in function(src, 'static void ios_log_ctx_frame(')
assert '"[srv-getctx]' in function(src, 'static void ios_log_srv_getctx(')
wow_predicate = function((root / "wine/server/process.h").read_text(),
                         "static inline int ios_process_is_wow64(")
assert "return process->machine == IMAGE_FILE_MACHINE_I386;" in wow_predicate
assert "(native->flags & SERVER_CTX_FLOATING_POINT)" in fill[neon:fill.index("f + IOS_SCF_V")]
assert "native->flags |= SERVER_CTX_FLOATING_POINT;" in fill
print("PASS: the vector capture is gated by MADEIRA_CTX_FP, runs while the thread is halted, and the "
      "frame override only replaces a capture that happened")

switch = function(src, "static int ios_ctx_fp_enabled(void)")
harness = r"""
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
static int frames, captures;
#define ios_log_ctx_frame(number, ...) assert((number) == ++frames)
#define ios_log_srv_getctx(number, ...) assert((number) == ++captures)
static void record(int held, int log_sub)
{
    struct { int ios_mach_suspended; } state = {held}, *thread = &state;
    static int n_sub, n_ctx;
    """ + logs + r"""
}
static const char *cfg_value;
static int madeira_cfg_get(const char *key, char *buf, size_t cap)
{
    if (strcmp(key, "env.MADEIRA_CTX_FP") || !cfg_value) return 0;
    snprintf(buf, cap, "%s", cfg_value);
    return 1;
}
/* the server's clock: the answer is kept for a second, so the checks step it */
typedef long long timeout_t;
#define TICKS_PER_SEC 10000000
static timeout_t monotonic_time;
""" + switch + r"""
#define CHECK(x) do { if (!(x)) { printf("failed line %d: %s\n", __LINE__, #x); return 1; } } while (0)
#define LATER (monotonic_time += TICKS_PER_SEC)
int main(void)
{
    for (int i = 0; i < 60; i++) record(1, 1);
    CHECK(!frames && !captures);
    record(0, 0);
    CHECK(!frames && captures == 1);
    for (int i = 0; i < 60; i++) record(0, 1);
    CHECK(frames == 48 && captures == 48);
    unsetenv("MADEIRA_CTX_FP");
    CHECK(ios_ctx_fp_enabled());
    LATER; setenv("MADEIRA_CTX_FP", "1", 1); CHECK(ios_ctx_fp_enabled());
    LATER; setenv("MADEIRA_CTX_FP", "0", 1); CHECK(!ios_ctx_fp_enabled());
    /* within the second the kept answer stands: no file read for a program that captures often */
    setenv("MADEIRA_CTX_FP", "1", 1); CHECK(!ios_ctx_fp_enabled());
    LATER; CHECK(ios_ctx_fp_enabled());
    LATER; cfg_value = "0"; CHECK(!ios_ctx_fp_enabled());
    LATER; cfg_value = "1"; setenv("MADEIRA_CTX_FP", "0", 1); CHECK(ios_ctx_fp_enabled());
    LATER; unsetenv("MADEIRA_CTX_FP"); cfg_value = "0"; CHECK(!ios_ctx_fp_enabled());
    return 0;
}
"""
with tempfile.TemporaryDirectory() as t:
    c = Path(t) / "switch.c"; c.write_text(harness)
    exe = Path(t) / "switch"
    subprocess.run(["cc", "-std=c11", "-D_POSIX_C_SOURCE=200809L", "-Wall", "-Wextra", "-Werror",
                    str(c), "-o", str(exe)], check=True)
    run = subprocess.run([str(exe)], capture_output=True, text=True)
    print(run.stdout, end="")
    run.check_returncode()
print("PASS: MADEIRA_CTX_FP unset or 1 captures, 0 restores zeroed registers, madeira.cfg wins over the environment")
