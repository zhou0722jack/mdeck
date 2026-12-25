#!/usr/bin/env python3
"""Host verification of the shared Steam FEX probe/compile-reason ABI headers
(build/fex-patches/steam_probe_abi.h, steam_compile_reason_abi.h) and full
55-patch FEX stack application, idempotency, and clean reversal on FEX@a43e0b91.
No IPA, no Wine execution, no product runtime builds.
"""
from pathlib import Path
import re
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
patches = root / 'build/fex-patches'


def find_submodule(name: str) -> Path:
    direct = root / name
    if (direct / '.git').exists() or (direct / 'FEXCore').exists():
        return direct
    common = Path(subprocess.check_output(
        ['git', '-C', str(root), 'rev-parse', '--git-common-dir'], text=True).strip())
    if not common.is_absolute():
        common = (root / common).resolve()
    cand = common.parent / name
    assert (cand / '.git').exists() or (cand / 'FEXCore').exists(), f'Missing {name} submodule'
    return cand


def patch_touched_existing_files(patch_files):
    names = set()
    for p in patch_files:
        # Strip optional unified-diff tab + timestamp suffix (e.g. patches 0006, 0056).
        for m in re.finditer(r'^--- a/([^\t\r\n]+)', p.read_text(encoding='utf-8', errors='replace'), re.M):
            names.add(m.group(1))
    return sorted(names)


program = r'''
#include <assert.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include "steam_probe_abi.h"
#include "steam_compile_reason_abi.h"

static struct sf_bridge b;
static uint64_t teb_buf[32];
static unsigned g_tid = 0x23c;
static uint64_t address(void) { return (uint64_t)(uintptr_t)teb_buf; }
static struct sf_ticket enter(unsigned stage) { return sf_enter(&b, address(), g_tid, stage); }
static void reset(uint64_t epoch) {
    __atomic_store_n(&b.active_epoch, epoch, __ATOMIC_RELEASE);
    assert(sf_enroll(&b, epoch, address(), 100, 0xe8, g_tid));
}

struct reader_ctx {
    struct sf_slot *slot;
    _Atomic int done;
};

static void *reader_fn(void *arg) {
    struct reader_ctx *ctx = (struct reader_ctx *)arg;
    while (!atomic_load(&ctx->done)) {
        if (sf_lock(ctx->slot)) {
            struct sf_metric m = ctx->slot->metric[SF_COMPILE];
            assert(m.samples <= m.calls && m.ticks == m.samples * 10);
            sf_unlock(ctx->slot);
        }
    }
    return NULL;
}

static void *worker_fn(void *arg) {
    (void)arg;
    for (unsigned i = 0; i < 10000; i++) {
        sf_leave(&b, enter(SF_COMPILE), 0, 10);
    }
    return NULL;
}

int main(void) {
    _Static_assert(sizeof(struct sf_metric) == 32 && offsetof(struct sf_slot, metric) == 40, "sf_metric layout");
    _Static_assert(sizeof(struct sf_slot) == 232 && offsetof(struct sf_bridge, slots) == 48, "sf_slot layout");
    _Static_assert(__atomic_always_lock_free(8, NULL), "64-bit atomics must be lock-free");

    /* Verify steam_compile_reason_abi.h helper behavior as well. */
    struct sr_fingerprint fp = sr_fingerprint_init();
    sr_fingerprint_block(&fp, 0x401000);
    assert(!fp.invalid && fp.shape != 0);

    b.magic = SF_MAGIC;
    b.bytes = sizeof(b);
    b.frequency = 24000000;
    teb_buf[0x48 / 8] = g_tid;
    assert(b.attached == 0 && !enter(SF_COMPILE).slot);

    reset(7);
    assert(!sf_enroll(&b, 7, address(), 100, 0xe8, 0));
    assert(!sf_enroll(&b, 7, address(), 101, 0xe8, g_tid + 4));
    assert(!sf_enter(&b, address(), g_tid + 4, SF_COMPILE).slot);

    struct sf_ticket t = enter(SF_COMPILE);
    assert(t.slot != NULL);
    struct sf_slot *slot = t.slot;
    sf_leave(&b, t, 100, 160);
    sf_leave(&b, enter(SF_COMPILE), 100, 130);
    assert(slot->metric[SF_COMPILE].calls == 2 && slot->metric[SF_COMPILE].samples == 2);
    assert(slot->metric[SF_COMPILE].ticks == 90 && slot->metric[SF_COMPILE].max_ticks == 60);

    for (unsigned i = 0; i < 128; i++) sf_leave(&b, enter(SF_LOOKUP), 100, 110);
    assert(slot->metric[SF_LOOKUP].calls == 128 && slot->metric[SF_LOOKUP].samples == 2 &&
           slot->metric[SF_LOOKUP].ticks == 20);

    /* Nonblocking reentry while gate held must drop, never wait. */
    assert(sf_lock(slot));
    assert(!enter(SF_COMPILE).slot);
    sf_unlock(slot);
    t = enter(SF_COMPILE);
    assert(sf_lock(slot));
    sf_leave(&b, t, 0, 20);
    sf_unlock(slot);
    assert(b.dropped == 2);

    /* Epoch cancellation prevents contamination across sessions. */
    t = enter(SF_COMPILE);
    __atomic_store_n(&b.active_epoch, 0, __ATOMIC_RELEASE);
    sf_leave(&b, t, 0, 1000);
    assert(!enter(SF_COMPILE).slot);
    reset(8);
    sf_leave(&b, t, 0, 1000);
    assert(slot->metric[SF_COMPILE].ticks == 0);
    assert(!sf_enroll(&b, 7, address(), 100, 0xe8, g_tid));

    /* Reversed clock must not record an overflowing duration. */
    sf_leave(&b, enter(SF_CLEAR), 200, 100);
    assert(slot->metric[SF_CLEAR].samples == 0);

    /* Bounded collision chain (max SF_PROBES = 4, no eviction). */
    struct sf_bridge collisions;
    memset(&collisions, 0, sizeof(collisions));
    collisions.active_epoch = 1;
    unsigned used = 0;
    for (uint64_t a = 0x7200010000ull; used < 5; a += 0x1000) {
        if (sf_hash(a) == 0) {
            int ok = sf_enroll(&collisions, 1, a, used + 1, 1, used + 1);
            assert(ok == (used < 4));
            used++;
        }
    }

    /* Concurrent producers and nonblocking snapshot reader. */
    reset(9);
    struct reader_ctx rctx = { slot, 0 };
    pthread_t reader, workers[4];
    assert(pthread_create(&reader, NULL, reader_fn, &rctx) == 0);
    for (unsigned k = 0; k < 4; k++) assert(pthread_create(&workers[k], NULL, worker_fn, NULL) == 0);
    for (unsigned k = 0; k < 4; k++) pthread_join(workers[k], NULL);
    atomic_store(&rctx.done, 1);
    pthread_join(reader, NULL);
    assert(slot->metric[SF_COMPILE].samples > 0 && slot->metric[SF_COMPILE].calls <= 40000);

    puts("PASS production steam_probe_abi.h + steam_compile_reason_abi.h: layout, default off, stride, nonblocking reentry, drops, epoch cancellation, collision bound, concurrent snapshots");
    return 0;
}
'''

# 1. Verify host-side ABI headers exist and match ntdll-unix includes.
for hdr, consumer in [
    ('steam_probe_abi.h', 'build/ntdll-unix/steam_hotspot.c'),
    ('steam_compile_reason_abi.h', 'build/ntdll-unix/steam_compile_log.c'),
]:
    assert (patches / hdr).is_file(), f'Missing {patches / hdr}'
    assert f'../fex-patches/{hdr}' in (root / consumer).read_text(), f'{consumer} missing include of {hdr}'

# 2. Verify full 55-patch FEX stack applies, is idempotent, passes check-fex-patches-applied.sh, and reverts cleanly.
fex_repo = find_submodule('FEX')
all_patches = sorted(patches.glob('*.patch'))
required = [
    '0001-windows-ios-smc-traps-per-16k-host-page.patch',
    '0002-windows-skip-own-memory-notifications-during-invalidation.patch',
    '0003-windows-skip-own-code-flushes-under-the-invalidation-lock.patch',
    '0004-windows-ios-mono-miss-store-outside-the-invalidation-lock.patch',
    '0030-madeira-0.2.183-vmeta-load-fence.patch',
    '0032-windows-ios-smc-simd-store-pair.patch',
    '0037-fexcore-aot-diskcache.patch',
    '0040-fexcore-aot-diskcache-rev3.patch',
    '0042-fex-codebuf-lockfix.patch',
    '0046-fex-jit-exit-stack-reset.patch',
    '0054-windows-ios-smc-generic-simd-store.patch',
    '0057-windows-exec-track-armada.patch',
    '0058-ios-wow64-region-c.patch',
    '0059-ios-m4-frintts-ecv-rpres.patch',
    '0060-write-priority-mutex-safe-ra-and-lean-read.patch',
]
present = {p.name for p in all_patches}
for req in required:
    assert req in present, f'Missing required FEX patch: {req}'

with tempfile.TemporaryDirectory(prefix='mdeck-steam-stages-') as tmp:
    work = Path(tmp)
    fex_work = work / 'FEX'
    fex_work.mkdir()
    subprocess.run(['git', 'init', '-q', str(fex_work)], check=True)
    names = patch_touched_existing_files(all_patches)
    for name in names:
        target = fex_work / name
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(subprocess.check_output(['git', '-C', str(fex_repo), 'show', 'HEAD:' + name]))

    patch_copy = work / 'build/fex-patches'
    shutil.copytree(patches, patch_copy)
    subprocess.run(['bash', str(patch_copy / 'apply.sh')], check=True)
    r_idem = subprocess.run(['bash', str(patch_copy / 'apply.sh')], capture_output=True, text=True, check=True)
    assert f'all {len(all_patches)} patches verified' in r_idem.stdout
    subprocess.run(['bash', str(patch_copy / 'check-fex-patches-applied.sh'), str(work)], check=True)

    # Archiving an object succeeds even if its C references and assembly labels
    # have different names. Link the patched translation unit for the actual device.
    if shutil.which('xcrun'):
        guest = fex_work / 'FEXCore/Source/Utils/GuestCodeRead.cpp'
        probe = work / 'guest-read.cpp'
        probe.write_text('''#include <FEXCore/Utils/GuestCodeRead.h>
int main() {
    char value = 0;
    uint64_t pc = 0;
    return !FEXCore::GuestCodeRead::Read(&value, "x", 1) || value != 'x' ||
           FEXCore::GuestCodeRead::HandleFault(&pc);
}
''')
        sdk = subprocess.check_output(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], text=True).strip()
        subprocess.run(['xcrun', '--sdk', 'iphoneos', 'clang++', '-target', 'arm64-apple-ios18.0',
                        '-isysroot', sdk, '-std=c++20', '-O2', '-DARCHITECTURE_arm64',
                        '-I', str(fex_work / 'FEXCore/include'), '-I', str(fex_repo / 'FEXCore/include'),
                        str(guest), str(probe), '-o', str(work / 'guest-read')], check=True)
        print('PASS: FEX guest read and fault labels link for arm64 iOS')

    # Compile and execute the real C11 ABI stress test under ASan+UBSan.
    src = work / 'probe.c'
    src.write_text(program)
    out = work / 'probe'
    cc = shutil.which('clang') or shutil.which('cc') or shutil.which('gcc')
    subprocess.run([cc, '-std=c11', '-O1', '-g', '-Wall', '-Wextra', '-Werror',
                    '-fsanitize=address,undefined', '-fno-sanitize-recover=all', '-pthread',
                    '-I', str(patches), str(src), '-o', str(out)], check=True)
    subprocess.run([str(out)], check=True, timeout=45)

    subprocess.run(['bash', str(patch_copy / 'apply.sh'), '--revert'], check=True)

print(f'PASS: full {len(all_patches)}-patch FEX stack apply/idempotency/check/revert + host Steam ABI contract verified')
