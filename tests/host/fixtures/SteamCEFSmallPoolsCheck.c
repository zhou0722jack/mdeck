#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "steam_cef_pools.h"

static const char run[] = "00000000-0000-4000-8000-000000000011";
static uint16_t helper[160];
static size_t chars;
static uint64_t bases[8], sizes[8];
static unsigned count, calls;

void madeira_steam_cef_address_failure(const char *value) { (void)value; abort(); }
void madeira_steam_initial_window_failure(const char *value) { (void)value; abort(); }

static unsigned fixed(void *context, uint64_t base, uint64_t size)
{
    (void)context;
    calls++;
    assert(base + size <= 0x8000000000ull);
    for (unsigned i = 0; i < count; i++)
        if (base < bases[i] + sizes[i] && bases[i] < base + size) return 0xc0000018u;
    assert(count < 8);
    bases[count] = base;
    sizes[count++] = size;
    return 0;
}

static int reserve(uint64_t hint, uint64_t size, uint64_t *placed)
{
    return ios_steam_cef_pool_reserve(run, 1, helper, chars, 0x8664, hint, size,
                                     0x2000, 1, 0x8000000000ull, fixed, NULL, placed);
}

int main(int argc, char **argv)
{
    assert(argc == 2);
    unsigned char *image = calloc(1, 0x166000);
    FILE *input = fopen(argv[1], "rb");
    assert(image && input && fread(image, 1, 0x166000, input) == 0x166000);
    fclose(input);
    assert(ios_steam_cef_pa126_image(image, 0x166000));
    const char *path = "C:\\Program Files\\Steam Client\\bin\\cef\\cef.win64\\steamwebhelper.exe";
    chars = strlen(path);
    for (size_t i = 0; i < chars; i++) helper[i] = (unsigned char)path[i];
    uint64_t placed = 0xfeed, small = 0x100000000ull, cage = 2 * small;
    assert(!reserve(0x135400000000ull, cage, &placed) && !calls);
    ios_steam_cef_pool_image(run, 1, helper, chars, 0x8664, image, 0x166000);
    assert(ios_steam_cef_cage_request(run, 1, helper, chars, 0x8664, 0x135400000000ull,
                                    cage, 0x2000, 1, 0x8000000000ull));
    assert(!ios_steam_cef_cage_request(run, 2, helper, chars, 0x8664, 0x135400000000ull,
                                     cage, 0x2000, 1, 0x8000000000ull));
    assert(!reserve(0x135400000000ull, 4 * small, &placed) && !calls);
    assert(!reserve(0x135400000001ull, cage, &placed) && !calls);
    assert(!reserve(0x7200000000ull, cage, &placed) && !calls);
    /* Place four full PA pools next to an occupied FEX range, then request
     * a full 8 GiB cage. No temporary doubled-size allocation is needed. */
    bases[0] = 0x7c00000000ull; sizes[0] = 4 * small; count = 1;
    for (unsigned i = 0; i < 4; i++)
    {
        uint64_t guard = (i & 1) ? 0x10000 : 0;
        assert(reserve(guard ? 0x1353ffff0000ull : 0x135400000000ull, small + guard, &placed));
        assert(!((placed + guard) & (small - 1)) && sizes[count - 1] == small + guard);
    }
    assert(reserve(0x135400000000ull, cage, &placed));
    assert(!(placed & (cage - 1)) && sizes[count - 1] == cage);
    unsigned before = calls;
    ios_steam_cef_pool_forget(run, 1);
    assert(!reserve(0x135400000000ull, cage, &placed) && calls == before);
    /* Revoking a process identity must not release memory still visible to
     * its outstanding native threads. Regular MEM_RELEASE owns teardown. */
    assert(count == 6);
    image[0xe3789] ^= 1;
    ios_steam_cef_pool_image(run, 1, helper, chars, 0x8664, image, 0x166000);
    assert(!ios_steam_cef_cage_request(run, 1, helper, chars, 0x8664, 0x135400000000ull,
                                     cage, 0x2000, 1, 0x8000000000ull));
    assert(!reserve(0x135400000000ull, small, &placed) && calls == before);
    image[0x4e0aa] ^= 1;
    assert(!ios_steam_cef_pa126_image(image, 0x166000));
    free(image);
    puts("PASS: paired 4 GiB build fingerprint, owner gates, four full pools, aligned 8 GiB cage, no doubled reserve and no premature release on identity revocation");
    return 0;
}
