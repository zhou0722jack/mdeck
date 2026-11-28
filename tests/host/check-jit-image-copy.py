#!/usr/bin/env python3
"""Exercise production image classification and reads on real Mach mappings."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
native = (root / "build/ntdll-unix/virtual_ios.c").read_text()


def function(signature):
    start = native.index(signature)
    return native[start:native.index("\n}\n", start) + 3]


copy_start = native.index('/* A user-space fault here would wait for virtual_mutex')
copy_end = native.index('ios_jit_scan_nonexec( "post-memcpy"', copy_start)
copy_body = native[copy_start:copy_end]
assert "memcpy(" not in copy_body
assert copy_body.index("ios_safe_read(") < copy_body.index("ios_jit_copy_refused = 1;")
assert native.index("ios_exec_image_view( base, size,") < native.index("if (!image_base || !image_size)")

harness = r'''
#include <assert.h>
#include <errno.h>
#include <pthread.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/mman.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#include "windef.h"
#include "winnt.h"
struct file_view { void *base; size_t size; unsigned protect; };
static struct file_view view;
static size_t host_page_mask;
#define ROUND_SIZE(base, size, mask) (((size) + ((uintptr_t)(base) & (mask)) + (mask)) & ~(mask))
static struct file_view *find_view(const void *base, size_t size)
{
    uintptr_t offset = (uintptr_t)base - (uintptr_t)view.base;
    return offset < view.size && size <= view.size - offset ? &view : NULL;
}
@READ@
@CLASSIFY@
static pthread_mutex_t virtual_mutex = PTHREAD_MUTEX_INITIALIZER;
static int ios_jit_copy_refused, published;
static int copy_image(void *image_base, size_t image_size, void *jit_rw_base)
{
    size_t offset = 0;
    @COPY@
    published++;
    return 0;
}
static void header(void *base, size_t size, int pe32)
{
    IMAGE_DOS_HEADER *dos = base;
    IMAGE_NT_HEADERS64 *nt = (void *)((char *)base + sizeof(*dos));
    dos->e_magic = IMAGE_DOS_SIGNATURE;
    dos->e_lfanew = sizeof(*dos);
    nt->Signature = IMAGE_NT_SIGNATURE;
    nt->FileHeader.SizeOfOptionalHeader = pe32 ? sizeof(IMAGE_OPTIONAL_HEADER32) : sizeof(IMAGE_OPTIONAL_HEADER64);
    nt->OptionalHeader.Magic = pe32 ? IMAGE_NT_OPTIONAL_HDR32_MAGIC : IMAGE_NT_OPTIONAL_HDR64_MAGIC;
    nt->OptionalHeader.SizeOfImage = size;
    nt->OptionalHeader.SizeOfHeaders = 0x1000;
}
static void *waiter(void *unused)
{
    (void)unused;
    assert(!pthread_mutex_lock(&virtual_mutex));
    assert(!pthread_mutex_unlock(&virtual_mutex));
    return NULL;
}
int main(void)
{
    size_t page = vm_page_size, span = page * 6;
    char *arena = mmap(NULL, span, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    char *destination = mmap(NULL, span, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    assert(arena != MAP_FAILED && destination != MAP_FAILED);
    host_page_mask = page - 1;
    memset(arena, 0x5a, span);
    header(arena, span, 0);
    view = (struct file_view){arena, span, 0};
    void *image = (void *)1;
    size_t size = 1;
    /* The old backward scan accepts this PE-looking anonymous allocation. */
    assert(ios_exec_image_view(arena + page, page, &image, &size) == 0);
    assert(!image && !size);
    view.protect = SEC_IMAGE;
    for (int pe32 = 0; pe32 < 2; pe32++)
    {
        header(arena, span, pe32);
        assert(ios_exec_image_view(arena + page, page, &image, &size) == 1);
        assert(image == arena && size == span);
    }
    /* A real image ending on a guest 4 KiB boundary accepts its last host page. */
    view.size = page + 0x1000;
    header(arena, view.size, 0);
    assert(ios_exec_image_view(arena + page, page, &image, &size) == 1);
    assert(size == view.size);
    assert(ios_exec_image_view(arena + page, page * 2, &image, &size) == -1);
    assert(ios_exec_image_view(arena + page, SIZE_MAX, &image, &size) == -1);
    view.size = span;
    header(arena, span * 100, 0);
    assert(ios_exec_image_view(arena + page, page, &image, &size) == -1);
    header(arena, span, 0);
    assert(!mprotect(arena, page, PROT_NONE));
    assert(ios_exec_image_view(arena + page, page, &image, &size) == -1);
    assert(!mprotect(arena, page, PROT_READ | PROT_WRITE));
    assert(ios_exec_image_view(arena + page, page, &image, &size) == 1);
    assert(!pthread_mutex_lock(&virtual_mutex));
    assert(copy_image(image, size, destination) == 0);
    assert(!memcmp(arena, destination, span) && published == 1);
    /* A real missing middle page must fail while holding the lock, then let
     * another thread acquire it. No exception-server round trip is needed. */
    published = 0;
    pthread_t thread;
    assert(!pthread_create(&thread, NULL, waiter, NULL));
    /* Create the waiter before opening the hole, so its stack/runtime setup
     * cannot allocate into that newly freed address. */
    assert(!munmap(arena + page * 2, page));
    assert(copy_image(image, size, destination) == -1);
    assert(ios_jit_copy_refused && !published && errno == EFAULT);
    assert(!pthread_mutex_unlock(&virtual_mutex));
    assert(!pthread_join(thread, NULL));
    assert(!munmap(arena, page * 2));
    assert(!munmap(arena + page * 3, page * 3));
    assert(!munmap(destination, span));
    puts("PASS real image views, anonymous PE bytes, rounded tails, corrupt/unreadable headers, safe copy and lock progress after a missing page");
}
'''
harness = harness.replace("@READ@", function("static int ios_safe_read("))
harness = harness.replace("@CLASSIFY@", function("static int ios_exec_image_view("))
harness = harness.replace("@COPY@", copy_body)
with tempfile.TemporaryDirectory(prefix="mdeck-jit-image-copy-") as directory:
    source = Path(directory) / "check.c"
    source.write_text(harness)
    executable = source.with_suffix("")
    subprocess.run(["cc", "-std=gnu11", "-Wall", "-Wextra", "-Werror",
                    "-fsanitize=address,undefined",
                    "-fno-sanitize-recover=all", "-I", str(root / "wine/include"),
                    str(source), "-o", str(executable)], check=True)
    subprocess.run([str(executable)], check=True, timeout=30)
