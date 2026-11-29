#!/usr/bin/env python3
"""Run the production PE placement policy with constrained and real Mach maps."""
from pathlib import Path
import subprocess
import tempfile


root = Path(__file__).resolve().parents[2]
virtual = (root / "build/ntdll-unix/virtual_ios.c").read_text()
start = virtual.index("static NTSTATUS map_image_view(")
mapper = virtual[start:virtual.index("\n}\n", start) + 3]

harness = r'''
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <mach/mach.h>
#include <mach/mach_vm.h>
typedef uintptr_t ULONG_PTR;
typedef size_t SIZE_T;
typedef unsigned ULONG;
typedef uint32_t NTSTATUS;
typedef int BOOL;
#define WINE_IOS 1
#define FALSE 0
#define STATUS_SUCCESS 0
#define STATUS_NO_MEMORY 0xc0000017u
#define STATUS_CONFLICTING_ADDRESSES 0xc0000018u
#define STATUS_INVALID_PARAMETER 0xc000000du
#define SEC_IMAGE 1
#define SEC_FILE 2
#define VPROT_COMMITTED 4
#define VPROT_READ 8
#define VPROT_EXEC 16
#define VPROT_WRITECOPY 32
#define IMAGE_FILE_DLL 0x2000
#define IMAGE_FILE_RELOCS_STRIPPED 1
#define IMAGE_FLAGS_ImageDynamicallyRelocated 4
#define MEM_TOP_DOWN 0x100000
#define IOS_WOW_GUEST_FLOOR 0x10000
#define min(a,b) ((a) < (b) ? (a) : (b))
#define max(a,b) ((a) > (b) ? (a) : (b))
static const ULONG_PTR limit_2g = 0x80000000, limit_4g = 0x100000000ull;
struct pe_image_info {
    uint64_t base, map_addr;
    unsigned machine, image_charact, image_flags;
};
struct file_view { void *base; };
static void *address_space_start, *user_space_limit, *host_addr_space_limit;
static ULONG_PTR ios_furniture_ceiling, guest_base;
static int ios_steam_cef_session_active;
static void *ios_scan_fail_addr;
static int ios_scan_fail_errno, ios_scan_fail_mach_result, ios_exe_win_stripped_request;
static struct { unsigned stage; int err; uint64_t addr, size; } ios_af;
static const char *ios_af_stage_name[] = {"none", "1", "2", "3", "4", "5", "6"};
static struct file_view result_view;
static struct { ULONG_PTR low, high; unsigned flags; } calls[16];
static unsigned call_count;
static NTSTATUS backend_error;
static ULONG_PTR available, available_size, blocked_start, blocked_end;
static int native_mode;
static ULONG_PTR ios_wow_base(void) { return guest_base; }
static ULONG_PTR ios_wow_image_ceiling(const struct pe_image_info *info)
{ (void)info; return 0xffffffffull; }
static ULONG_PTR get_wow_user_space_limit(void) { return 0xffffffffull; }
static int ios_wow_laa_high_images(void) { return 0; }
static int is_machine_64bit(unsigned machine) { return machine != 0x14c; }
static void *wine_server_get_ptr(uint64_t base) { return (void *)(uintptr_t)base; }
static void ios_exe_win_commit_claim(void *base, SIZE_T size, int success)
{ (void)base; (void)size; (void)success; }
static NTSTATUS map_view(struct file_view **out, void *base, size_t size,
    unsigned flags, unsigned prot, ULONG_PTR low, ULONG_PTR high, size_t align)
{
    (void)prot; (void)align;
    assert(call_count < 16);
    calls[call_count].low = low;
    calls[call_count].high = high;
    calls[call_count++].flags = flags;
    if (high && low >= high) return STATUS_INVALID_PARAMETER;
    if (backend_error) return backend_error;
    if (native_mode)
    {
        if (low < ios_furniture_ceiling) return STATUS_NO_MEMORY;
        for (ULONG_PTR candidate = low; candidate <= high && size - 1 <= high - candidate;
             candidate += 0x10000)
        {
            mach_vm_address_t address = candidate;
            kern_return_t kr = mach_vm_map(mach_task_self(), &address, size, 0,
                VM_FLAGS_FIXED, MEMORY_OBJECT_NULL, 0, 0,
                VM_PROT_READ | VM_PROT_WRITE, VM_PROT_ALL, VM_INHERIT_COPY);
            if (kr != KERN_SUCCESS) continue;
            assert(address == candidate);
            result_view.base = (void *)(uintptr_t)address;
            *out = &result_view;
            return STATUS_SUCCESS;
        }
        return STATUS_NO_MEMORY;
    }
    ULONG_PTR candidate = base ? (ULONG_PTR)base : max(low, available);
    if (candidate < low || candidate > high || size - 1 > high - candidate ||
        candidate < available || candidate - available > available_size ||
        size > available_size - (candidate - available))
        return STATUS_NO_MEMORY;
    if (candidate < blocked_end && candidate + size > blocked_start)
        return STATUS_NO_MEMORY;
    result_view.base = (void *)candidate;
    *out = &result_view;
    return STATUS_SUCCESS;
}
''' + mapper + r'''
static void reset(void)
{
    address_space_start = (void *)0x10000;
    user_space_limit = (void *)0x8000000000ull;
    host_addr_space_limit = user_space_limit;
    ios_furniture_ceiling = 0x73ffff0000ull;
    guest_base = 0;
    ios_steam_cef_session_active = 0;
    available = 0x7400000000ull;
    available_size = 0x1000000;
    blocked_start = blocked_end = 0;
    backend_error = 0;
    call_count = 0;
}
static NTSTATUS load_size(struct pe_image_info *image, size_t size, ULONG_PTR low, ULONG_PTR high)
{
    struct file_view *view = NULL;
    NTSTATUS status = map_image_view(&view, image, size, low, high, 0, 0);
    if (!status) assert(view && view->base == result_view.base);
    return status;
}
static NTSTATUS load(struct pe_image_info *image, ULONG_PTR low, ULONG_PTR high)
{
    return load_size(image, 0x423000, low, high);
}
int main(void)
{
    struct pe_image_info image = { .base = 0x180000000ull, .machine = 0x8664,
        .image_charact = IMAGE_FILE_DLL, .image_flags = IMAGE_FLAGS_ImageDynamicallyRelocated };
    reset();
    assert(load(&image, 0, 0) == STATUS_SUCCESS);
    assert(call_count == 4);
    assert(calls[3].low == ios_furniture_ceiling);
    assert(calls[3].high == 0x7fffffffffull);
    assert(calls[3].flags == MEM_TOP_DOWN);
    assert((ULONG_PTR)result_view.base == available);
    puts("PASS exhausted low range retries the 4.14 MiB AMD64 image above the internal ceiling");

    reset();
    assert(load(&image, 0, ios_furniture_ceiling - 1) == STATUS_NO_MEMORY);
    assert(call_count == 3);
    reset();
    assert(load(&image, 0x7500000000ull, 0) == STATUS_NO_MEMORY);
    assert(calls[call_count - 1].low == 0x7500000000ull);
    reset();
    available = 0x7500000000ull;
    assert(load(&image, available, 0) == STATUS_SUCCESS);
    assert(call_count == 2 && calls[1].low == available);
    assert(calls[1].high == 0x7fffffffffull);
    reset();
    host_addr_space_limit = (void *)(available + 0x423000);
    assert(load(&image, 0, 0) == STATUS_SUCCESS);
    assert(calls[3].high == available + 0x423000 - 1);
    reset();
    host_addr_space_limit = (void *)(available + 0x423000 - 1);
    assert(load(&image, 0, 0) == STATUS_NO_MEMORY);
    reset();
    user_space_limit = (void *)(available + 0x423000 - 1);
    assert(load(&image, 0, 0) == STATUS_NO_MEMORY);
    puts("PASS explicit upper/lower limits and inclusive host/user boundaries remain binding");

    reset();
    available = image.base;
    assert(load(&image, 0, 0) == STATUS_SUCCESS && call_count == 1);
    reset();
    backend_error = STATUS_INVALID_PARAMETER;
    assert(load(&image, 0, 0) == STATUS_INVALID_PARAMETER && call_count == 3);
    reset();
    blocked_start = available; blocked_end = available + available_size;
    assert(load(&image, 0, 0) == STATUS_NO_MEMORY);
    reset();
    ios_furniture_ceiling = 0;
    assert(load(&image, 0, 0) == STATUS_SUCCESS && call_count == 2);
    reset();
    host_addr_space_limit = (void *)ios_furniture_ceiling;
    assert(load(&image, 0, 0) == STATUS_NO_MEMORY && call_count == 3);
    puts("PASS preferred placement, non-memory errors, occupied ranges and a disabled ceiling preserve behavior");

    reset();
    image.machine = 0x14c;
    assert(load(&image, 0, 0) == STATUS_NO_MEMORY && call_count == 3);
    reset();
    guest_base = 0x7100000000ull;
    assert(load(&image, 0, 0) == STATUS_NO_MEMORY && call_count == 2);
    assert(calls[1].low == guest_base + IOS_WOW_GUEST_FLOOR);
    assert(calls[1].high == guest_base + 0xffffffffull);
    image.machine = 0xaa64;
    reset();
    assert(load(&image, 0, 0) == STATUS_SUCCESS);
    puts("PASS 32-bit and WoW64 windows stay bounded, native ARM64 may use the high fallback");

    /* Exercise the extracted policy against real no-overwrite Mach maps.
     * The low range is exhausted by the backend. Two occupied high slots
     * retain their contents, and the image lands in the next free slot. */
    reset();
    mach_vm_address_t arena = limit_4g + 0x1000000;
    const size_t span = 0x800000, blockers = 0x20000;
    assert(mach_vm_map(mach_task_self(), &arena, span, 0xffff, VM_FLAGS_ANYWHERE,
        MEMORY_OBJECT_NULL, 0, 0, VM_PROT_READ | VM_PROT_WRITE, VM_PROT_ALL,
        VM_INHERIT_COPY) == KERN_SUCCESS);
    assert(arena > limit_4g);
    memset((void *)(uintptr_t)arena, 0x5a, blockers);
    assert(mach_vm_deallocate(mach_task_self(), arena + blockers, span - blockers) == KERN_SUCCESS);
    ios_furniture_ceiling = arena;
    user_space_limit = host_addr_space_limit = (void *)(uintptr_t)(arena + span);
    native_mode = 1;
    assert(load(&image, 0, 0) == STATUS_SUCCESS);
    assert((ULONG_PTR)result_view.base == arena + blockers);
    for (size_t i = 0; i < blockers; i++) assert(((unsigned char *)(uintptr_t)arena)[i] == 0x5a);
    memset(result_view.base, 0x6b, 0x423000);
    const size_t mapped_size = (0x423000 + vm_page_size - 1) & ~(size_t)(vm_page_size - 1);
    assert(mach_vm_deallocate(mach_task_self(), arena + blockers, mapped_size) == KERN_SUCCESS);
    assert(mach_vm_deallocate(mach_task_self(), arena, blockers) == KERN_SUCCESS);
    puts("PASS real Mach high-address placement preserves both occupied slots and writes the new image span");

    /* Build 98: when a Win64 Steam CEF session is active, fallback images prefer
     * the non-CEF-slot 0x74 and 0x76 pockets (below 64 KiB guards) before 0x78..0x7c. */
    native_mode = 0;
    reset();
    ios_steam_cef_session_active = 1;
    available = 0x7410000000ull;
    available_size = 0x800000000ull;
    assert(load_size(&image, 0x0d400000, 0, 0) == STATUS_SUCCESS);
    assert(call_count == 4);
    assert(calls[3].low == 0x7400000000ull && calls[3].high == 0x74ffff0000ull - 1);
    assert((ULONG_PTR)result_view.base == 0x7410000000ull);

    /* Guarded-pool guard pages at 0x74ffff0000 / 0x76ffff0000 must never be entered by pockets. */
    reset();
    ios_steam_cef_session_active = 1;
    available = 0x74ffff0000ull;
    available_size = 0x10000000ull;
    assert(load_size(&image, 0x0d400000, 0, 0) == STATUS_SUCCESS);
    assert(call_count == 6);
    assert(calls[3].low == 0x7400000000ull && calls[3].high == 0x74ffff0000ull - 1);
    assert(calls[4].low == 0x7600000000ull && calls[4].high == 0x76ffff0000ull - 1);
    assert(calls[5].low == ios_furniture_ceiling && calls[5].high == 0x7fffffffffull);
    assert((ULONG_PTR)result_view.base == 0x74ffff0000ull);

    reset();
    ios_steam_cef_session_active = 1;
    available = 0x76ffff0000ull;
    available_size = 0x10000000ull;
    assert(load_size(&image, 0x0d400000, 0, 0) == STATUS_SUCCESS);
    assert(call_count == 6);
    assert(calls[4].low == 0x7600000000ull && calls[4].high == 0x76ffff0000ull - 1);
    assert(calls[5].low == ios_furniture_ceiling && calls[5].high == 0x7fffffffffull);
    assert((ULONG_PTR)result_view.base == 0x76ffff0000ull);

    /* Pocket 0 full -> lands in pocket 1 (0x7600000000..0x76fffeffff). */
    reset();
    ios_steam_cef_session_active = 1;
    available = 0x7400000000ull;
    available_size = 0x800000000ull;
    blocked_start = 0x7400000000ull;
    blocked_end = 0x7500000000ull;
    assert(load_size(&image, 0x0d400000, 0, 0) == STATUS_SUCCESS);
    assert(call_count == 5);
    assert(calls[4].low == 0x7600000000ull && calls[4].high == 0x76ffff0000ull - 1);
    assert((ULONG_PTR)result_view.base == 0x7600000000ull);

    /* Both pockets full -> still falls back to full range (0x7b) without failing. */
    reset();
    ios_steam_cef_session_active = 1;
    available = 0x7bef2b0000ull;
    available_size = 0x10000000ull;
    assert(load_size(&image, 0x0d400000, 0, 0) == STATUS_SUCCESS);
    assert(call_count == 6);
    assert(calls[5].low == ios_furniture_ceiling && calls[5].high == 0x7fffffffffull);
    assert((ULONG_PTR)result_view.base == 0x7bef2b0000ull);

    /* host_addr_space_limit clamps pocket high cleanly. */
    reset();
    ios_steam_cef_session_active = 1;
    available = 0x7400000000ull;
    available_size = 0x100000000ull;
    host_addr_space_limit = (void *)0x7450000000ull;
    assert(load_size(&image, 0x0d400000, 0, 0) == STATUS_SUCCESS);
    assert(call_count == 4);
    assert(calls[3].low == 0x7400000000ull && calls[3].high == 0x744fffffffull);
    assert((ULONG_PTR)result_view.base == 0x7400000000ull);
    puts("PASS CEF session fallback prefers 0x74/0x76 pockets below guards before 0x78..0x7f");
}
'''

with tempfile.TemporaryDirectory(prefix="mdeck-image-address-") as directory:
    source = Path(directory) / "placement.c"
    source.write_text(harness)
    executable = source.with_suffix("")
    subprocess.run(["cc", "-std=gnu11", "-Wall", "-Wextra", "-Werror",
                    "-fsanitize=address,undefined", "-fno-sanitize-recover=all",
                    str(source), "-o", str(executable)], check=True)
    subprocess.run([str(executable)], check=True)
