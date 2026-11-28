#!/usr/bin/env python3
"""Exercise production Mach scan jumps and pthread-exit startup cleanup."""
from pathlib import Path
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
virtual = (root / "build/ntdll-unix/virtual_ios.c").read_text()
loader = (root / "build/ntdll-unix/loader_ios.c").read_text()


def function(source, signature):
    start = source.index(signature)
    return source[start:source.index("\n}\n", start) + 3]


scan = r'''
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
#define ROUND_ADDR(addr, mask) ((void *)((uintptr_t)(addr) & ~(uintptr_t)(mask)))
static uint64_t region_base, region_size;
static int query_error, released;
static kern_return_t fake_region(vm_map_t task, mach_vm_address_t *base,
    mach_vm_size_t *size, vm_region_flavor_t flavor, vm_region_info_t info,
    mach_msg_type_number_t *count, mach_port_t *object)
{
    (void)task; (void)flavor; (void)info; (void)count;
    if (query_error || !region_size || *base >= region_base + region_size)
        return KERN_INVALID_ADDRESS;
    *base = region_base;
    *size = region_size;
    *object = 42;
    return KERN_SUCCESS;
}
static kern_return_t fake_deallocate(ipc_space_t task, mach_port_name_t object)
{
    (void)task;
    assert(object == 42);
    released++;
    return KERN_SUCCESS;
}
#define mach_vm_region fake_region
#define mach_port_deallocate fake_deallocate
''' + function(virtual, "static int ios_skip_occupied( void *addr,") + r'''
static void check(uint64_t start, uint64_t size, int down, int expected, uint64_t target)
{
    void *next = (void *)0xdead;
    int result = ios_skip_occupied((void *)(uintptr_t)start, size, 0xffff, down, &next);
    assert(result == expected);
    if (result) assert((uintptr_t)next == target);
    else assert(next == (void *)0xdead);
}
int main(void)
{
    region_base = 0x200000; region_size = 0x40000;
    check(0x100000, 0x180000, 0, 1, 0x240000);
    check(0x100000, 0x180000, 1, 1, 0x80000);
    check(0x200000, 0x10000, 0, 1, 0x240000);
    check(0x210000, 0x10000, 1, 1, 0x1f0000);
    check(0x100000, 0x100000, 0, 0, 0);
    check(0x240000, 0x10000, 0, 0, 0);
    check(0x100000, 0, 0, 0, 0);
    query_error = 1;
    check(0x200000, 0x10000, 0, 0, 0);
    query_error = 0;
    region_base = UINT64_MAX - 0xffff; region_size = 0x8000;
    check(UINT64_MAX - 0x1000, 0x2000, 0, 0, 0);
    region_base = UINT64_MAX - 0xffff; region_size = 0xfffe;
    check(UINT64_MAX - 0xffff, 0x100, 0, 0, 0);
    region_base = 0x200000; region_size = 0x40000;
    /* Every skipped aligned candidate must overlap the observed region. */
    for (uint64_t start = 0x10000; start < 0x400000; start += 0x10000)
        for (uint64_t size = 0x10000; size <= 0x200000; size += 0x10000)
            for (int down = 0; down <= 1; down++)
            {
                void *next;
                int hit = ios_skip_occupied((void *)(uintptr_t)start, size, 0xffff, down, &next);
                int overlap = start < region_base + region_size && start + size > region_base;
                assert(hit == overlap);
                if (!hit) continue;
                uint64_t target = (uintptr_t)next;
                assert(down ? target < start : target > start);
                uint64_t low = down ? target + 0x10000 : start;
                uint64_t high = down ? start : target - 0x10000;
                for (uint64_t skipped = low; skipped <= high; skipped += 0x10000)
                    assert(skipped < region_base + region_size && skipped + size > region_base);
            }
    assert(released > 100);
    puts("PASS production Mach scan handles tail collisions, boundaries, both directions and port release");
}
'''

state_start = loader.index("struct ios_child_startup_state\n")
state_end = loader.index("static void ios_child_boot_key_dtor", state_start)
startup_start = loader.index("        {\n            struct ios_child_startup_state startup_state")
startup_end = loader.index('\n        dprintf(STDERR_FILENO, "[Wine child] PE loaded:', startup_start)
startup = r'''
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <unistd.h>
typedef struct { unsigned Machine; void *TransferAddress; } SECTION_IMAGE_INFORMATION;
typedef struct { int unused; } WOW_PEB;
static SECTION_IMAGE_INFORMATION main_image_info, registered;
static WOW_PEB original_wow, child_wow, *wow_peb;
static int mode, destructor_called, registration_called;
static pthread_key_t key;
static void unix_init_startup_info(void)
{
    main_image_info.Machine = 0x8664;
    main_image_info.TransferAddress = (void *)0x1234;
    wow_peb = &child_wow;
    if (mode == 1) pthread_exit((void *)77);
    if (mode == 2) { main_image_info.Machine = 0x14c; return; }
    wow_peb = NULL;
}
static void ios_register_proc_ident(void *peb, const SECTION_IMAGE_INFORMATION *info)
{
    assert(peb == (void *)0x8000);
    registered = *info;
    registration_called++;
}
#define CHILD_STAGE(stage) ((void)0)
''' + loader[state_start:state_end] + r'''
static void key_destructor(void *arg)
{
    (void)arg;
    assert(main_image_info.Machine == 0xaa64);
    assert(main_image_info.TransferAddress == (void *)0x5555);
    assert(wow_peb == (mode == 2 ? &child_wow : &original_wow));
    destructor_called++;
}
static void *start_child(void *arg)
{
    void *child_peb = (void *)0x8000;
    (void)arg;
    assert(pthread_setspecific(key, (void *)1) == 0);
''' + loader[startup_start:startup_end] + r'''
    assert(main_image_info.Machine == 0xaa64);
    assert(registered.Machine == (mode == 2 ? 0x14c : 0x8664));
    /* A later AMD64 child under this session must select private EC ntdll. */
    assert(!(main_image_info.Machine == 0x8664));
    return NULL;
}
int main(void)
{
    assert(pthread_key_create(&key, key_destructor) == 0);
    const int modes[] = {1, 0, 2, 1, 0};
    for (unsigned i = 0; i < sizeof(modes) / sizeof(modes[0]); i++)
    {
        pthread_t thread;
        void *result;
        mode = modes[i];
        main_image_info = (SECTION_IMAGE_INFORMATION){0xaa64, (void *)0x5555};
        wow_peb = &original_wow;
        registration_called = 0;
        assert(pthread_create(&thread, NULL, start_child, NULL) == 0);
        assert(pthread_join(thread, &result) == 0);
        assert(result == (mode == 1 ? (void *)77 : NULL));
        assert(registration_called == (mode != 1));
    }
    assert(destructor_called == 5);
    pthread_key_delete(key);
    puts("PASS production startup scope restores session identity before thread destructors after failed and successful boots");
}
'''

with tempfile.TemporaryDirectory(prefix="mdeck-child-startup-va-") as directory:
    for name, source in (("scan", scan), ("startup", startup)):
        path = Path(directory) / f"{name}.c"
        path.write_text(source)
        executable = path.with_suffix("")
        subprocess.run(["cc", "-std=gnu11", "-Wall", "-Wextra", "-Werror",
                        "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
                        "-pthread", str(path), "-o", str(executable)], check=True)
        subprocess.run([str(executable)], check=True)
