#!/usr/bin/env python3
"""Exercise the PE fence FIFO and wait loop without a GPU or Windows host."""
from pathlib import Path
import shutil
import subprocess
import tempfile

src = (Path(__file__).resolve().parents[2] / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text()


def function(signature):
    start = src.index(signature)
    return src[start:src.index('\n}', start) + 2]


fixture = r'''
#include <assert.h>
#include <limits.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
typedef uint64_t UINT64, ULONGLONG;
typedef unsigned DWORD;
typedef int HRESULT;
#define DXGI_ERROR_DEVICE_REMOVED (-1)
#define S_OK 0
#define FAILED(hr) ((hr) < 0)
#define ERROR_TIMEOUT 1460
#define EnterCriticalSection(lock) assert(++*(lock) == 1)
#define LeaveCriticalSection(lock) assert(--*(lock) == 0)
#define InterlockedExchange(p, v) __atomic_exchange_n(p, v, __ATOMIC_SEQ_CST)
#define InterlockedIncrement(p) (++*(p))
#define d3d12_log(...) ((void)0)
struct mad_fence_job { unsigned value; };
struct mad_device {
    struct mad_fence_job *fence_jobs;
    unsigned fence_head, nfence_jobs, fence_jobs_cap;
    int device_lost;
};
struct mad_fence { int lock, cv; UINT64 committed, value, submitted; };
static unsigned g_perf_qwait_sleeps;
static UINT64 now;
static struct mad_fence fence;
static int fail, signal_at;
static UINT64 GetTickCount64(void) { return now; }
static int GetLastError(void) { return fail ? 1 : ERROR_TIMEOUT; }
static int SleepConditionVariableCS(int *cv, int *lock, DWORD timeout) {
    assert(cv == &fence.cv && *lock && timeout == 5000 - now);
    if (fail) return 0;
    /* One spurious wake per ms, followed by either a commit or a timeout. */
    if (++now == (unsigned)signal_at) fence.committed = 7;
    return now < 5000;
}
'''
fixture += '\n'.join(function(sig) for sig in (
    'static int mad_grow(void **arr', 'static struct mad_fence_job *mad_fence_push(',
    'static int mad_fence_pop(', 'static HRESULT mad_wait_committed('))
fixture += r'''
int main(void) {
    struct mad_device d = {0};
    struct mad_fence_job job;
    unsigned head = 0, tail = 0;
    for (unsigned i = 0; i < 1000; ++i) {
        for (unsigned j = 0; j < 50; ++j) mad_fence_push(&d)->value = tail++;
        for (unsigned j = 0; j < 37; ++j)
            assert(mad_fence_pop(&d, &job) && job.value == head++);
    }
    while (mad_fence_pop(&d, &job)) assert(job.value == head++);
    assert(head == tail);
    free(d.fence_jobs);
    fence.submitted = 7;
    signal_at = 4200;
    assert(mad_wait_committed(&d, &fence, 7) == S_OK && now == 4200);
    fence.value = 8;
    assert(mad_wait_committed(&d, &fence, 8) == S_OK && now == 4200);
    now = 0;
    assert(FAILED(mad_wait_committed(&d, &fence, 9)) && d.device_lost && now == 5000);
    assert(FAILED(mad_wait_committed(&d, &fence, 7)));
    now = d.device_lost = 0;
    fail = 1;
    assert(FAILED(mad_wait_committed(&d, &fence, 9)) && d.device_lost && !now);
}
'''
with tempfile.TemporaryDirectory() as tmp:
    exe = Path(tmp) / 'fences'
    subprocess.run([shutil.which('clang') or 'cc', '-std=c11', '-O2', '-Wall', '-Werror',
                    '-x', 'c', '-', '-o', exe], input=fixture, text=True, check=True)
    subprocess.run([exe], check=True)
print('PASS D3D12 wrapped FIFO growth, spurious wakes, delayed commit, timeout and wait failure')
