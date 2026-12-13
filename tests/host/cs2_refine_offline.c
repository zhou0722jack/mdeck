/* Offline check: USER_DISPATCH skip unresolved host PC, then record/refine guest RIP.
 * Mirrors build/ntdll-unix/cs2_crash.c CS_USER_DISPATCH branch without Wine deps. */
#include <stdio.h>
#include <stdint.h>
#include <string.h>
#include <assert.h>

enum { CS_UNKNOWN = 0, CS_RENDER = 1, CS_USER_DISPATCH = 4 };

struct cs2_site { unsigned image, offset, stamp, size; };
struct cs2_fault {
    struct cs2_site site;
    unsigned tid, access, source;
    unsigned char low_addr;
};
struct counts { unsigned faults, dropped; struct cs2_fault fault; int ready; };

static uintptr_t GUEST = 0x73FA0DA74Eull;
static uintptr_t HOST  = 0x135807d1Cull;

static struct cs2_site wine_site(uintptr_t site) {
    if (site == GUEST)
        return (struct cs2_site){ CS_RENDER, 0x4a74e, 0xabcd, 0x600000 };
    return (struct cs2_site){0};
}

static void av_user_dispatch(struct counts *c, unsigned tid, uintptr_t site,
                             unsigned access, uintptr_t fault_addr) {
    struct cs2_site candidate = wine_site(site);
    if (!candidate.image) return;
    if (c->ready && c->fault.tid == tid && c->fault.source == CS_USER_DISPATCH) {
        c->fault.access = access;
        c->fault.site = candidate;
        c->fault.low_addr = fault_addr < 0x10000u ? 1 : 0;
        return;
    }
    if (++c->faults == 1) {
        c->fault.tid = tid;
        c->fault.access = access;
        c->fault.source = CS_USER_DISPATCH;
        c->fault.site = candidate;
        c->fault.low_addr = fault_addr < 0x10000u ? 1 : 0;
        c->ready = 1;
    } else c->dropped++;
}

int main(void) {
    struct counts c;
    memset(&c, 0, sizeof c);

    av_user_dispatch(&c, 0x2f4, GUEST, 0, 8);
    assert(c.faults == 1);
    assert(c.fault.site.image == CS_RENDER && c.fault.site.offset == 0x4a74e);
    assert(c.fault.low_addr == 1 && c.fault.source == CS_USER_DISPATCH);
    assert(c.dropped == 0);

    memset(&c, 0, sizeof c);
    av_user_dispatch(&c, 0x2f4, HOST, 0, 8);
    assert(c.faults == 0 && !c.ready);
    av_user_dispatch(&c, 0x2f4, GUEST, 0, 8);
    assert(c.faults == 1);
    assert(c.fault.site.image == CS_RENDER && c.fault.site.offset == 0x4a74e);
    av_user_dispatch(&c, 0x2f4, GUEST, 0, 8);
    assert(c.faults == 1 && c.dropped == 0);
    assert(c.fault.site.offset == 0x4a74e);

    puts("PASS cs2 refine offline: skip host, record/refine guest, faults==1");
    return 0;
}
