/* Compiled by check-cs2-diagnostics.py using the production virtual_ios.c slice. */
#include <assert.h>
#include <limits.h>
#include <stddef.h>
#include <stdint.h>
#include <strings.h>
#include "../../build/madeira_cfg.h"
#include "windef.h"
#include "winternl.h"

static uint64_t generation;
uint64_t madeira_mem_policy_session_gen(void) { return generation; }

/* Only the platform adapters are simulated. The input is counted UTF-16,
 * with an intentionally non-terminated basename and an optional NT prefix. */
static NTSTATUS test_utf8(char *buf, DWORD cap, DWORD *len, const WCHAR *src, DWORD bytes)
{
    *len = bytes / sizeof(WCHAR);
    assert(*len <= cap);
    for (DWORD i = 0; i < *len; i++) {
        assert(src[i] < 128);
        buf[i] = (char)src[i];
    }
    return 0;
}
#define RtlUnicodeToUTF8N test_utf8
#ifndef F_GETPATH
#define F_GETPATH 50
#endif
static int test_path(int fd, int op, char *buf)
{
    assert(fd == 42 && op == F_GETPATH);
    strcpy(buf, "/games/bin/Tier0.dll");
    return 0;
}
#define fcntl test_path
#include "mapper.h"

static void configure(const char *path, const char *value)
{
    FILE *f = fopen(path, "w");
    assert(f);
    fprintf(f, "ignore-volatile-metadata = %s\n[steam]\nignore-volatile-metadata = 1\n", value);
    assert(!fclose(f));
}

static void check(const char *path, int expected, int variant)
{
    _Alignas(16) char image[4096], want[4096];
    WCHAR w[256];
    size_t n = path ? strlen(path) : 0;
    assert(n < 255);
    for (size_t i = 0; i < n; i++) w[i] = path[i];
    w[n] = 'X';
    UNICODE_STRING name = {n * 2, n * 2, w};
    memset(image, 0, sizeof(image));
    IMAGE_DOS_HEADER *dos = (void *)image;
    dos->e_magic = IMAGE_DOS_SIGNATURE;
    dos->e_lfanew = 0x80;
    IMAGE_NT_HEADERS64 *nt = (void *)(image + dos->e_lfanew);
    nt->Signature = IMAGE_NT_SIGNATURE;
    nt->FileHeader.Machine = variant == 1 ? IMAGE_FILE_MACHINE_ARM64 : IMAGE_FILE_MACHINE_AMD64;
    nt->FileHeader.SizeOfOptionalHeader = variant == 9 ? 32 : sizeof(nt->OptionalHeader);
    nt->OptionalHeader.Magic = variant == 2 ? IMAGE_NT_OPTIONAL_HDR32_MAGIC : IMAGE_NT_OPTIONAL_HDR64_MAGIC;
    nt->OptionalHeader.NumberOfRvaAndSizes = variant == 3 ? 10 : 16;
    nt->OptionalHeader.ImageBase = (uintptr_t)image;
    nt->OptionalHeader.SizeOfImage = sizeof(image);
    nt->OptionalHeader.CheckSum = 0xabcdef;
    IMAGE_DATA_DIRECTORY *dir = &nt->OptionalHeader.DataDirectory[IMAGE_DIRECTORY_ENTRY_LOAD_CONFIG];
    IMAGE_LOAD_CONFIG_DIRECTORY64 *lc = (void *)(image + 0x400);
    dir->VirtualAddress = variant == 4 ? sizeof(image) - 8 : 0x400;
    dir->Size = variant == 5 ? 0x100 : sizeof(*lc);
    memset(lc, 0x5a, sizeof(*lc));
    lc->Size = variant == 6 ? 0x100 : sizeof(*lc);
    const uint64_t pref = 0x180000000ull;
    lc->VolatileMetadataPointer = variant == 7 ? 0 : (variant == 8 ? pref : (uintptr_t)image) + 0x600;
    DWORD md[] = {24, 1, 0x700, 8, 0x800, 8};
    memcpy(image + 0x600, md, sizeof(md));
    memcpy(want, image, sizeof(image));
    if (expected) memset(want + 0x400 + 0x100, 0, 8);
    ios_ignore_volatile_metadata(image, sizeof(image), (IMAGE_NT_HEADERS *)nt, pref, path ? &name : NULL, 42);
    assert(!memcmp(image, want, sizeof(image)));
}

int main(void)
{
    setenv("MADEIRA_DOCS_DIR", ".", 1);
    unsetenv("MADEIRA_CFG_GAME");
    check("tier0.dll", 1, 0);
    check("\\??\\C:\\Program Files (x86)\\Steam\\game\\bin\\win64\\TIER0.DLL", 1, 8);
    check("/games/bin/tIeR0.dLl", 1, 0);
    check("/game/ReNderSystemDX11.dll", 1, 0);
    check(NULL, 1, 0);
    check("", 1, 0);
    check("tier0_s64.dll", 0, 0);
    check("not_tier0.dll", 0, 0);
    check("tier0.dll.bak", 0, 0);
    check("tier0.dll/client.dll", 0, 0);
    check("engine2.dll", 0, 0);
    for (int i = 1; i <= 7; i++) check("tier0.dll", 0, i);
    check("tier0.dll", 0, 9);

    configure("madeira.cfg", "off");
    check("tier0.dll", 1, 0); /* frozen until the next session */
    const char *off[] = {"0", "Off", "false", "none", "no", NULL};
    const char *on[] = {"1", "ALL", "true", "*", "on", "yes", NULL};
    for (int i = 0; off[i]; i++) {
        configure("madeira.cfg", off[i]);
        generation++;
        check("tier0.dll", 0, 0);
        check("rendersystemdx11.dll", 0, 0);
        check("client.dll", 0, 0);
    }
    for (int i = 0; on[i]; i++) {
        configure("madeira.cfg", on[i]);
        generation++;
        check("client.dll", 1, 0);
        check("tier0_s64.dll", 1, 0);
        check("game.exe", 1, 0);
    }
    setenv("MADEIRA_CFG_GAME", "profile.cfg", 1);
    configure("profile.cfg", "  fOo.DLL , \t , Bar.dll ;  CLIENT.dll  ");
    generation++;
    check("foo.dll", 1, 0);
    check("Z:\\sub\\bar.DLL", 1, 0);
    check("client.dll", 1, 0);
    check("tier0.dll", 0, 0);
    check("oo.dll", 0, 0);
    configure("profile.cfg", "  ");
    generation++;
    check("tier0.dll", 1, 0);
    check("client.dll", 0, 0);
    puts("PASS vmeta mapper: exact NT/Unix/fd names, policy aliases, game override, session refresh, PE64 byte integrity");
    return 0;
}
