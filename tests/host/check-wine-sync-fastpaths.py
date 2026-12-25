#!/usr/bin/env python3
"""Compile the patched futex layouts and stress their synchronization contract."""
from pathlib import Path
import os
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
pe_patch = (ROOT / "build/windows-runtime/patches/0004-sync-fastpaths.patch").read_text()
unix_patch = (ROOT / "build/ntdll-unix/patches/0002-futex-queue-cachelines.patch").read_text()
clang = os.environ.get("CLANG") or shutil.which("clang")
assert clang, "clang is required for the PE layout and concurrency fixtures"


def added_hunk_for(patch, struct_header):
    lines = patch.splitlines()
    start = None
    for idx, line in enumerate(lines):
        if line.startswith("@@") and struct_header in line:
            start = idx + 1
            break
    assert start is not None, f"missing hunk for {struct_header}"
    added = []
    for line in lines[start:]:
        if line.startswith(("@@", "diff --git ")):
            break
        if line.startswith("+") and not line.startswith("+++"):
            added.append(line[1:])
    body = "\n".join(added)
    return "volatile LONG waiters;\n" + body.split("volatile LONG waiters;", 1)[1]


pe_layout = added_hunk_for(pe_patch, "struct futex_queue")
unix_layout = added_hunk_for(unix_patch, "struct ios_shared_futex_queue")

layout_source = f'''
typedef __SIZE_TYPE__ size_t;
typedef int LONG;
#define offsetof(type, member) __builtin_offsetof(type, member)
struct list {{ void *next, *prev; }};
struct futex_queue {{ struct list queue; LONG lock;
{pe_layout}

#if __SIZEOF_POINTER__ == 8
struct ios_shared_futex_queue {{ void *next, *prev; LONG lock;
{unix_layout}
_Static_assert(offsetof(struct futex_queue, queue) == offsetof(struct ios_shared_futex_queue, next), "PE/Unix head");
_Static_assert(offsetof(struct futex_queue, lock) == offsetof(struct ios_shared_futex_queue, lock), "PE/Unix lock");
_Static_assert(offsetof(struct futex_queue, waiters) == offsetof(struct ios_shared_futex_queue, waiters), "PE/Unix waiters");
_Static_assert(sizeof(struct futex_queue) == sizeof(struct ios_shared_futex_queue), "PE/Unix size");
_Static_assert(_Alignof(struct futex_queue) == _Alignof(struct ios_shared_futex_queue), "PE/Unix alignment");
#endif
'''


stress_source = r'''
#define _XOPEN_SOURCE 700
#include <assert.h>
#include <pthread.h>
#include <sched.h>
#include <stdatomic.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

enum { THREADS = 4, ROUNDS = 3000, LOCK_ROUNDS = 50000, BUCKETS = 256 };
struct srw_lock {
    pthread_mutex_t mutex;
    pthread_cond_t changed;
    unsigned readers, waiting_writers;
    int writer;
};
struct bucket {
    pthread_mutex_t mutex;
    pthread_cond_t changed;
    _Atomic unsigned waiters;
};
static struct srw_lock srw = { PTHREAD_MUTEX_INITIALIZER, PTHREAD_COND_INITIALIZER, 0, 0, 0 };
static struct bucket queues[BUCKETS];
static _Atomic int exclusive_active, shared_active;
struct address_slot { _Atomic int value; unsigned char padding[12]; };
static struct address_slot addresses[THREADS + 1];
static _Atomic uint64_t protected_total;

static struct bucket *queue_for(const _Atomic int *address)
{
    return &queues[((uintptr_t)address >> 4) % BUCKETS];
}

static void acquire_exclusive(void)
{
    pthread_mutex_lock(&srw.mutex);
    ++srw.waiting_writers;
    while (srw.writer || srw.readers) pthread_cond_wait(&srw.changed, &srw.mutex);
    --srw.waiting_writers;
    srw.writer = 1;
    pthread_mutex_unlock(&srw.mutex);
    assert(atomic_fetch_add(&exclusive_active, 1) == 0);
    assert(atomic_load(&shared_active) == 0);
}

static void release_exclusive(void)
{
    assert(atomic_fetch_sub(&exclusive_active, 1) == 1);
    pthread_mutex_lock(&srw.mutex);
    srw.writer = 0;
    pthread_cond_broadcast(&srw.changed);
    pthread_mutex_unlock(&srw.mutex);
}

static void acquire_shared(void)
{
    pthread_mutex_lock(&srw.mutex);
    while (srw.writer || srw.waiting_writers) pthread_cond_wait(&srw.changed, &srw.mutex);
    ++srw.readers;
    pthread_mutex_unlock(&srw.mutex);
    assert(atomic_load(&exclusive_active) == 0);
    atomic_fetch_add(&shared_active, 1);
}

static void release_shared(void)
{
    atomic_fetch_sub(&shared_active, 1);
    pthread_mutex_lock(&srw.mutex);
    assert(srw.readers);
    if (!--srw.readers) pthread_cond_broadcast(&srw.changed);
    pthread_mutex_unlock(&srw.mutex);
}

static void wait_on_address(_Atomic int *address, int expected)
{
    struct bucket *q = queue_for(address);
    pthread_mutex_lock(&q->mutex);
    atomic_fetch_add_explicit(&q->waiters, 1, memory_order_relaxed);
    atomic_thread_fence(memory_order_seq_cst);
    while (atomic_load_explicit(address, memory_order_acquire) == expected)
        pthread_cond_wait(&q->changed, &q->mutex);
    atomic_fetch_sub_explicit(&q->waiters, 1, memory_order_release);
    pthread_mutex_unlock(&q->mutex);
}

static void wake_address_single(_Atomic int *address)
{
    struct bucket *q = queue_for(address);
    atomic_thread_fence(memory_order_seq_cst);
    if (!atomic_load_explicit(&q->waiters, memory_order_acquire)) return;
    pthread_mutex_lock(&q->mutex);
    pthread_cond_signal(&q->changed);
    pthread_mutex_unlock(&q->mutex);
}

static void wake_address_all(_Atomic int *address)
{
    struct bucket *q = queue_for(address);
    atomic_thread_fence(memory_order_seq_cst);
    if (!atomic_load_explicit(&q->waiters, memory_order_acquire)) return;
    pthread_mutex_lock(&q->mutex);
    pthread_cond_broadcast(&q->changed);
    pthread_mutex_unlock(&q->mutex);
}

static void *worker(void *opaque)
{
    intptr_t id = (intptr_t)opaque;
    for (int i = 0; i < LOCK_ROUNDS; ++i) {
        if ((i + id) & 1) {
            acquire_exclusive();
            atomic_fetch_add(&protected_total, 1);
            release_exclusive();
        } else {
            acquire_shared();
            (void)atomic_load(&protected_total);
            release_shared();
        }
    }
    for (int i = 0; i < ROUNDS; ++i) {
        wait_on_address(&addresses[id].value, i);
        wait_on_address(&addresses[THREADS].value, i);
    }
    return NULL;
}

static void wait_for_waiters(struct bucket *q, unsigned count)
{
    for (unsigned spin = 0; spin < 10000000; ++spin) {
        if (atomic_load_explicit(&q->waiters, memory_order_acquire) == count) return;
        sched_yield();
    }
    fprintf(stderr, "waiter count did not reach %u (got %u)\n", count,
            atomic_load_explicit(&q->waiters, memory_order_relaxed));
    abort();
}

int main(void)
{
    pthread_t threads[THREADS];
    for (unsigned i = 0; i < BUCKETS; ++i) {
        pthread_mutex_init(&queues[i].mutex, NULL);
        pthread_cond_init(&queues[i].changed, NULL);
    }
    for (intptr_t i = 0; i < THREADS; ++i) assert(!pthread_create(&threads[i], NULL, worker, (void *)i));

    for (int round = 0; round < ROUNDS; ++round) {
        for (unsigned i = 0; i < THREADS; ++i) {
            struct bucket *q = queue_for(&addresses[i].value);
            wait_for_waiters(q, 1);
            atomic_store_explicit(&addresses[i].value, round + 1, memory_order_release);
            wake_address_single(&addresses[i].value);
        }
        wait_for_waiters(queue_for(&addresses[THREADS].value), THREADS);
        atomic_store_explicit(&addresses[THREADS].value, round + 1, memory_order_release);
        wake_address_all(&addresses[THREADS].value);
    }

    for (unsigned i = 0; i < THREADS; ++i) assert(!pthread_join(threads[i], NULL));
    for (unsigned i = 0; i < BUCKETS; ++i) assert(!atomic_load(&queues[i].waiters));
    assert(!atomic_load(&exclusive_active) && !atomic_load(&shared_active));
    assert(atomic_load(&protected_total) == (uint64_t)THREADS * (LOCK_ROUNDS / 2));
    printf("PASS %d threads, %d alternating shared/exclusive lock rounds each, %d single/all wake rounds, zero waiters\n",
           THREADS, LOCK_ROUNDS, ROUNDS);
    return 0;
}
'''


with tempfile.TemporaryDirectory(prefix="wine-sync-fastpaths-") as temp:
    temp = Path(temp)
    layout = temp / "futex-layout.c"
    layout.write_text(layout_source)
    subprocess.run([clang, "-std=c11", "-Wall", "-Wextra", "-Werror", "-D_WIN64",
                    "-fsyntax-only", str(layout)], check=True)
    subprocess.run([clang, "-target", "i386-unknown-linux-gnu", "-std=c11", "-Wall", "-Wextra", "-Werror",
                    "-fsyntax-only", str(layout)], check=True)

    stress = temp / "sync-stress.c"
    binary = temp / "sync-stress"
    stress.write_text(stress_source)
    subprocess.run([clang, "-std=c11", "-O2", "-Wall", "-Wextra", "-Werror", "-pthread",
                    str(stress), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True, timeout=90)

assert "MemoryBarrier();" in pe_patch
assert pe_patch.index("InterlockedIncrement( &queue->waiters )") < pe_patch.index("MemoryBarrier();")
assert "table.stride == sizeof(struct futex_queue)" in pe_patch
assert "table.count == ARRAY_SIZE(futex_queues)" in pe_patch
assert "0xf00e" in pe_patch and "0xf00e" in unix_patch
print("PASS clang PE layouts: x86_64 and i386; Unix shared layout matches PE x86_64")
