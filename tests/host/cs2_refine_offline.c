/* Host offline regression linking the REAL production cs2_crash.c and
 * CS2CrashReport.h (pure C summary/probe formatting). Runs on both Linux (gcc)
 * and macOS (clang) without Wine/Xcode deps. */
#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <math.h>
#include <assert.h>
#include <unistd.h>
#include <sched.h>

static uint64_t g_clock_ns = 100000000000ull;
#define CS2_CLOCK() (g_clock_ns)
#define CS2_TEST_HAS_VM_HELPERS 1
#define CS2_REPORT_NO_OBJC 1

#include "../../build/ntdll-unix/cs2_crash.c"
#include "../../app/Madeira/Winios/CS2CrashReport.h"

/* Synthetic guest virtual address space (never logged by production code). */
static const uintptr_t RENDER_BASE = 0x73fa090000ull;
static const size_t    RENDER_SIZE = 0x4b4000u;
static const uintptr_t GUEST_CRASH = 0x73fa090000ull + 0x4a74eu;
static const uintptr_t GUEST_CALLER = 0x73fa090000ull + 0x51234u;
static const uintptr_t TIER_BASE   = 0x70bcb30000ull;
static const uintptr_t TIER_CRASH  = 0x70bcb30000ull + 0x5693fu;
static const uintptr_t OTHER_SITE  = 0x73e7e71234ull;
static const uintptr_t HOST_JIT_PC = 0x135807d1cull;

static const uintptr_t NODE_VA     = 0x73827fb170ull;
static const uintptr_t QUEUE_VA    = 0x738297da00ull;
static const uintptr_t STACK_VA    = 0x7287cbfa60ull;

/* Synthetic memory regions mapped into our test memory reader. */
static uint8_t g_node_16k[16384];
static uint8_t g_queue_4k[4096];
static uint8_t g_stack_4k[4096];
static uint8_t g_pe_buf[0x2000];
static unsigned g_node_page_state = 0;
static unsigned g_queue_page_state = 0;
static struct cs2_vm_class_out g_vm_class;
static struct cs2_reclaim_out g_reclaim_out;
static int g_inject_peer = 0;

struct cs2_site cs2_wine_site(uint64_t token, uintptr_t site) {
    if (!token) return (struct cs2_site){0};
    if (site >= RENDER_BASE && site < RENDER_BASE + RENDER_SIZE)
        return (struct cs2_site){ CS_RENDER, (unsigned)(site - RENDER_BASE), 0x1234abcd, (unsigned)RENDER_SIZE };
    if (site >= TIER_BASE && site < TIER_BASE + 0x400000u)
        return (struct cs2_site){ CS_TIER, (unsigned)(site - TIER_BASE), 0x55556666, 0x400000u };
    if (site >= 0x73e7e70000ull && site < 0x73e7f70000ull)
        return (struct cs2_site){ CS_OTHER_IMAGE, (unsigned)(site - 0x73e7e70000ull), 0x99990000, 0x100000u };
    return (struct cs2_site){0};
}

int cs2_wine_image_range(uint64_t token, unsigned image_id, uintptr_t *base_out, size_t *size_out) {
    if (!token || (image_id != CS_RENDER && image_id != CS_TIER)) return 0;
    if (base_out) *base_out = image_id == CS_TIER ? TIER_BASE : RENDER_BASE;
    if (size_out) *size_out = sizeof g_pe_buf;
    return 1;
}

void cs2_vm_classify_pair(void *owner_peb, uintptr_t node_addr, uintptr_t queue_addr,
                          struct cs2_vm_class_out *out) {
    (void)owner_peb; (void)node_addr; (void)queue_addr;
    if (out) *out = g_vm_class;
}

void cs2_reclaim_check_pair(uintptr_t node_addr, uintptr_t queue_addr, struct cs2_reclaim_out *out) {
    (void)node_addr; (void)queue_addr;
    if (out) *out = g_reclaim_out;
}

void cs2_peer_threads_probe(uint64_t token, void *owner_peb, unsigned self_tid,
                            uintptr_t node_addr, uintptr_t queue_addr, struct cs2_null_diag *diag) {
    (void)token; (void)owner_peb; (void)self_tid; (void)node_addr; (void)queue_addr;
    if (!g_inject_peer || !diag) return;
    diag->peers_valid = 1;
    diag->peers_checked = 7;
    diag->peers_running = 2;
    diag->peers_in_render = 1;
    diag->peers_in_pop_fn = 1;
    diag->peers_hold_node = 1;
    diag->peers_hold_queue = 1;
    diag->peer_match_n = 1;
    diag->peer_matches[0] = (struct cs2_peer_match){
        .tid = 0x300,
        .rva = 0x4a762,
        .role = CS_ROLE_GLOBPOOL,
        .role_idx = 3,
        .run_state = 1,
        .image = CS_RENDER,
        .flags = CS_PF_HOLDS_NODE | CS_PF_HOLDS_QUEUE | CS_PF_IN_POP_FN | CS_PF_IN_RENDER
    };
}

static int mock_read_mem(uintptr_t addr, void *dst, size_t len) {
    uintptr_t n16 = NODE_VA & ~(uintptr_t)16383u;
    uintptr_t q4  = QUEUE_VA & ~(uintptr_t)4095u;
    uintptr_t s4  = STACK_VA & ~(uintptr_t)4095u;
    if (g_node_page_state == 0 && addr >= n16 && addr + len <= n16 + sizeof g_node_16k) {
        memcpy(dst, g_node_16k + (addr - n16), len);
        return 1;
    }
    if (g_queue_page_state == 0 && addr >= q4 && addr + len <= q4 + sizeof g_queue_4k) {
        memcpy(dst, g_queue_4k + (addr - q4), len);
        return 1;
    }
    if (addr >= s4 && addr + len <= s4 + sizeof g_stack_4k) {
        memcpy(dst, g_stack_4k + (addr - s4), len);
        return 1;
    }
    if (addr >= TIER_BASE && addr + len <= TIER_BASE + sizeof g_pe_buf) {
        memcpy(dst, g_pe_buf + (addr - TIER_BASE), len);
        return 1;
    }
    if (addr >= RENDER_BASE && addr + len <= RENDER_BASE + sizeof g_pe_buf) {
        memcpy(dst, g_pe_buf + (addr - RENDER_BASE), len);
        return 1;
    }
    return 0;
}

static unsigned mock_query_page(uintptr_t addr) {
    uintptr_t n16 = NODE_VA & ~(uintptr_t)16383u;
    uintptr_t q4  = QUEUE_VA & ~(uintptr_t)4095u;
    if (addr < 0x10000u) return 2;
    if (addr >= n16 && addr < n16 + sizeof g_node_16k) return g_node_page_state;
    if (addr >= q4 && addr < q4 + sizeof g_queue_4k) return g_queue_page_state;
    return 2;
}

static void write_u16(uint8_t *p, uint16_t v) { memcpy(p, &v, 2); }
static void write_u32(uint8_t *p, uint32_t v) { memcpy(p, &v, 4); }
static void write_u64(uint8_t *p, uint64_t v) { memcpy(p, &v, 8); }

/* Build a minimal valid PE64 image with Load Config + Volatile Metadata. */
static void build_synthetic_pe_vmeta(int mark_4a6e4, int mark_4a6e8, int fn_in_range) {
    memset(g_pe_buf, 0, sizeof g_pe_buf);
    write_u16(g_pe_buf + 0x00, 0x5a4du);        /* MZ */
    write_u32(g_pe_buf + 0x3c, 0x80u);          /* e_lfanew */
    write_u32(g_pe_buf + 0x80, 0x00004550u);    /* PE\0\0 */
    write_u16(g_pe_buf + 0x80 + 0x18, 0x020bu); /* PE32+ */
    write_u64(g_pe_buf + 0x80 + 0x30, RENDER_BASE);
    write_u32(g_pe_buf + 0x80 + 0x84, 16u);     /* NumberOfRvaAndSizes */
    write_u32(g_pe_buf + 0x80 + 0xd8, 0x400u);  /* LoadConfig RVA */
    write_u32(g_pe_buf + 0x80 + 0xdc, 0x140u);  /* LoadConfig Size */

    /* LoadConfig64 at 0x400 */
    write_u32(g_pe_buf + 0x400, 0x140u);
    write_u64(g_pe_buf + 0x400 + 0x100, RENDER_BASE + 0x600u); /* VolatileMetadataPointer */

    /* IMAGE_VOLATILE_METADATA at 0x600 */
    write_u32(g_pe_buf + 0x600 + 0x00, 24u);
    write_u32(g_pe_buf + 0x600 + 0x04, 1u);
    write_u32(g_pe_buf + 0x600 + 0x08, 0x700u); /* VolatileAccessTable RVA */
    uint32_t acc_n = 0;
    write_u32(g_pe_buf + 0x700 + (acc_n++) * 4u, 0x4a6c5u);
    write_u32(g_pe_buf + 0x700 + (acc_n++) * 4u, 0x4a6d7u);
    if (mark_4a6e4) write_u32(g_pe_buf + 0x700 + (acc_n++) * 4u, 0x4a6e4u);
    if (mark_4a6e8) write_u32(g_pe_buf + 0x700 + (acc_n++) * 4u, 0x4a6e8u);
    write_u32(g_pe_buf + 0x600 + 0x0c, acc_n * 4u);

    write_u32(g_pe_buf + 0x600 + 0x10, 0x800u); /* VolatileInfoRangeTable RVA */
    if (fn_in_range) {
        write_u32(g_pe_buf + 0x800 + 0x00, 0x4a600u);
        write_u32(g_pe_buf + 0x800 + 0x04, 0x300u);
        write_u32(g_pe_buf + 0x600 + 0x14, 8u);
    } else {
        write_u32(g_pe_buf + 0x800 + 0x00, 0x10000u);
        write_u32(g_pe_buf + 0x800 + 0x04, 0x100u);
        write_u32(g_pe_buf + 0x600 + 0x14, 8u);
    }
}

static void setup_frame(uint64_t r8, uint64_t rdx, uint64_t r10, uint64_t ret_addr) {
    memset(g_stack_4k, 0, sizeof g_stack_4k);
    size_t off = STACK_VA & 4095u;
    write_u64(g_stack_4k + off + 0x20, r8);
    write_u64(g_stack_4k + off + 0x28, rdx);
    write_u64(g_stack_4k + off + 0x48, ret_addr);
    write_u64(g_stack_4k + off + 0x60, r10);
}

static void setup_queue(uint64_t head_ptr, uint64_t head_cnt, uint64_t tail_ptr,
                        uint64_t tail_cnt, int32_t count) {
    memset(g_queue_4k, 0, sizeof g_queue_4k);
    size_t off = QUEUE_VA & 4095u;
    write_u64(g_queue_4k + off + 0x00, head_ptr);
    write_u64(g_queue_4k + off + 0x08, head_cnt);
    write_u64(g_queue_4k + off + 0x10, tail_ptr);
    write_u64(g_queue_4k + off + 0x18, tail_cnt);
    memcpy(g_queue_4k + off + 0x20, &count, 4);
}

static void start_session(uint64_t tok, void *peb) {
    cs2_arm(tok);
    assert(cs2_enabled() == tok);
    cs2_bind(tok, peb, 0x2d0, 0x2d4);
    cs2_note_thread_name(tok, 0x2d4, "MainThrd");
    cs2_enter(peb, 0x2d0, 0x2f4);
    cs2_note_thread_name(tok, 0x2f4, "GlobPool/0");
    cs2_note_thread_name(tok, 0x300, "GlobPool/3");
    cs2_note_thread_name(tok, 0x310, "GlobPool/7");
    cs2_note_thread_name(tok, 0x344, "SecretCustomName");
}

static void capture_summary(const struct cs2_counts *c, char *buf, size_t cap) {
    struct crash_row row;
    memset(&row, 0, sizeof row);
    row.t = 115.5;
    row.owner = 0x2d4;
    row.c = *c;
    FILE *tmp = tmpfile();
    assert(tmp);
    int saved = dup(STDERR_FILENO);
    assert(saved >= 0);
    fflush(stderr);
    assert(dup2(fileno(tmp), STDERR_FILENO) >= 0);
    crashPrint(&row, 100.0, "final");
    crashSummary(&row, 100.0, 1, c->exit_code);
    fflush(stderr);
    assert(dup2(saved, STDERR_FILENO) >= 0);
    close(saved);
    rewind(tmp);
    size_t n = fread(buf, 1, cap - 1, tmp);
    buf[n] = 0;
    fclose(tmp);
}

static void assert_privacy(const char *out) {
    static const char *const forbidden[] = {
        "73827fb170", "738297da00", "73fa0da74e", "7287cbfa60", "135807d1c",
        "secretcustomname", "private", "steamclient", "not self", "hwnd",
        "client=", "stack", "password", "token=", "\\"
    };
    size_t len = strlen(out);
    char *low = malloc(len + 1);
    assert(low);
    for (size_t i = 0; i <= len; i++) {
        char ch = out[i];
        low[i] = (ch >= 'A' && ch <= 'Z') ? (char)(ch + 32) : ch;
    }
    for (size_t i = 0; i < sizeof(forbidden) / sizeof(forbidden[0]); i++) {
        if (strstr(low, forbidden[i])) {
            fprintf(stderr, "PRIVACY FAIL: found '%s' in:\n%s\n", forbidden[i], out);
            assert(0);
        }
    }
    free(low);
}

static atomic_uint arrivals;
static void *concurrent_av(void *arg) {
    unsigned tid = (unsigned)(uintptr_t)arg;
    atomic_fetch_add(&arrivals, 1);
    while (atomic_load(&arrivals) < CS2_USER_AV_SLOTS) sched_yield();
    cs2_av_at(cs2_enabled(), tid, CS_USER_DISPATCH, TIER_CRASH, 1, 0);
    return NULL;
}

static void test_concurrent_claims(void *peb) {
    for (unsigned round = 0; round < 32; round++) {
        pthread_t threads[CS2_USER_AV_SLOTS];
        start_session(100 + round, peb);
        atomic_store(&arrivals, 0);
        for (unsigned i = 0; i < CS2_USER_AV_SLOTS; i++)
            assert(!pthread_create(&threads[i], NULL, concurrent_av, (void *)(uintptr_t)(0x400 + i)));
        for (unsigned i = 0; i < CS2_USER_AV_SLOTS; i++)
            assert(!pthread_join(threads[i], NULL));
        for (unsigned i = 0; i < CS2_USER_AV_SLOTS; i++)
            assert(find_user_av(atomic_load(&current), 0x400 + i, NULL));
    }
}

int main(void) {
    void *peb = (void *)0x110b74000ull;
    char out[8192];
    struct cs2_counts c;

    /* Test 1: tid == 0 must not leak bank writers across > 4 sessions. */
    for (uint64_t tok = 1; tok <= 8; tok++) {
        cs2_arm(tok);
        assert(cs2_enabled() == tok);
        cs2_bind(tok, peb, 0x2d0, 0x2d4);
        cs2_av_at(tok, 0, CS_USER_DISPATCH, GUEST_CRASH, 0, 8);
        cs2_av_at(tok, 0, CS_SECOND_CHANCE, GUEST_CRASH, 0, 8);
        cs2_arm(0);
    }

    /* Test 2: Foreign process / non-CS2 thread rejected by unixcall_ios_cs2_av_note. */
    start_session(10, peb);
    cs2_leave(); /* detach current thread from CS2 */
    struct ios_cs2_av_note_params note;
    memset(&note, 0, sizeof note);
    note.size = sizeof note;
    note.version = 2;
    note.site = GUEST_CRASH;
    note.fault_addr = 8;
    note.tid = 0x999;
    note.pid = 0x999;
    note.access = 0;
    assert(unixcall_ios_cs2_av_note(&note) == 0);
    assert(cs2_snapshot_counts(10, &c) && c.faults == 0 && c.user_av_seen == 0);
    /* Invalid size/version returns STATUS_INVALID_PARAMETER. */
    note.version = 99;
    assert((unsigned)unixcall_ios_cs2_av_note(&note) == 0xC000000Du);

    /* Test 3: Concurrent pop + Volatile Metadata omission + peer holding node +
     * earlier handled AV on another thread + secondary SEH AV + duplicate USER_DISPATCH! */
    start_session(11, peb);
    g_clock_ns = 112000000000ull;
    g_node_page_state = 0;
    g_queue_page_state = 0;
    memset(g_node_16k, 0, sizeof g_node_16k);
    /* [r8+0] == 0, [r8+8] != 0 => field-only zeroing! */
    write_u64(g_node_16k + (NODE_VA & 16383u) + 8u, 0x1122334455667788ull);
    uintptr_t other_node = NODE_VA + 64u;
    write_u64(g_node_16k + (other_node & 16383u), QUEUE_VA);
    setup_queue(other_node, 0x5880ull, other_node, 0x5880ull, 0);
    setup_frame(NODE_VA, 0x587full, QUEUE_VA, GUEST_CALLER);
    build_synthetic_pe_vmeta(/*mark_4a6e4=*/0, /*mark_4a6e8=*/1, /*fn_in_range=*/1);
    g_vm_class = (struct cs2_vm_class_out){
        .node_backing = CS_BACK_ANON, .queue_backing = CS_BACK_ANON,
        .node_vprot = CS_VPROT_COMMIT_RW, .queue_vprot = CS_VPROT_COMMIT_RW,
        .node_view_flags = CS_VF_OWNER_CS2 | CS_VF_SAME_VIEW
    };
    g_reclaim_out = (struct cs2_reclaim_out){ .hit_mask = 0, .total = 2696, .guest_n = 0, .fex_n = 128 };
    g_inject_peer = 1;

    /* Unresolved host JIT PC skipped; benign earlier AV on thread 0x344 isolated. */
    cs2_av_at(11, 0x2f4, CS_USER_DISPATCH, HOST_JIT_PC, 0, 8);
    cs2_av_at(11, 0x344, CS_USER_DISPATCH, OTHER_SITE, 0, 0x123456);
    assert(cs2_snapshot_counts(11, &c) && c.faults == 0 && c.user_av_seen == 1);

    /* Real crash on 0x2f4 (GlobPool/0): T1 probe runs. */
    cs2_probe_t1_with_io(11, 0x2f4, GUEST_CRASH, 8, NODE_VA, QUEUE_VA, 0x587full, 0,
                         STACK_VA, NODE_VA, 0x5880ull, QUEUE_VA, 1,
                         mock_read_mem, mock_query_page);
    /* Duplicate USER_DISPATCH (e.g. call_user_exception_dispatcher) must NOT wipe probe! */
    cs2_av_at(11, 0x2f4, CS_USER_DISPATCH, GUEST_CRASH, 0, 8);
    /* Secondary non-candidate AV on 0x2f4 inside SEH crash handler must NOT overwrite probe! */
    cs2_av_at(11, 0x2f4, CS_USER_DISPATCH, OTHER_SITE, 0, 0x20);
    /* Another thread 0x2f8 probing must NOT overwrite 0x2f4's probe! */
    cs2_av_at(11, 0x2f8, CS_USER_DISPATCH, GUEST_CRASH, 0, 8);
    cs2_null_probe_tid(11, 0x2f8, 1, 1, 2);

    g_clock_ns = 115226000000ull;
    cs2_terminate(0xc0000005u);
    g_clock_ns = 115228000000ull;
    cs2_end_child(11, peb, 0xc0000005u);

    assert(cs2_snapshot_counts(11, &c));
    assert(c.faults == 1 && c.dropped == 0);
    assert(c.secondary_av_ignored == 1);
    assert(c.fault.tid == 0x2f4 && c.fault.source == CS_USER_DISPATCH);
    assert(c.fault.role == CS_ROLE_GLOBPOOL && c.fault.role_idx == 0);
    assert(c.fault.node_link == 0 && c.fault.link_eq_queue == 0 && c.fault.node_page == 0);
    assert(c.fault.diag.valid == 1 && c.fault.diag.t1_valid == 1);
    assert(c.fault.diag.node_zero_scope == CS_ZERO_FIELD_ONLY);
    assert(c.fault.diag.head_eq_node == 0 && c.fault.diag.head_cnt_rel == CS_CNT_AHEAD && c.fault.diag.head_cnt_delta == 1);
    assert(c.fault.diag.vmeta_status == 2 && c.fault.diag.vmeta_fn_in_range == 1);
    assert(!(c.fault.diag.vmeta_loads_mask & (1u << 3))); /* +4A6E4 NOT volatile */
    assert((c.fault.diag.vmeta_loads_mask & (1u << 4)));  /* +4A6E8 IS volatile */
    assert(c.fault.diag.caller.image == CS_RENDER && c.fault.diag.caller.offset == 0x51234u);
    assert(c.fault.diag.frame_intact == 1 && c.fault.diag.reg_consistent == 1);
    assert(c.fault.diag.peers_hold_node == 1 && c.fault.diag.peers_in_pop_fn == 1);
    capture_summary(&c, out, sizeof out);
    assert_privacy(out);
    assert(strstr(out, "signature=render-candidate"));
    assert(strstr(out, "thread_role=globpool/0"));
    assert(strstr(out, "fault_source=user-dispatch"));
    assert(strstr(out, "evidence_class=concurrent-pop"));
    assert(strstr(out, "zero_scope=field-only"));
    assert(strstr(out, "head_eq_node=0"));
    assert(strstr(out, "head_cnt=ahead+1"));
    assert(strstr(out, "vmeta=present"));
    assert(strstr(out, "vmeta_4a6e4=0 vmeta_4a6e8=1"));
    assert(strstr(out, "caller_mod=rendersystemdx11.dll caller_rva=0x51234"));
    assert(strstr(out, "peer_thread pid=2d0 tid=300 role=globpool/3 run=running"));

    /* Test 4: Decommit-as-RW-zero scenario (all-zero 16KB page + uncommitted vprot + VM ring decommit hit). */
    start_session(12, peb);
    g_inject_peer = 0;
    g_clock_ns = 111500000000ull;
    cs2_vm_note(CS_VM_DECOMMIT, CS_VMSUB_NONE, NODE_VA & ~(uintptr_t)16383u, 65536u, peb, 0x310);
    g_clock_ns = 112000000000ull;
    memset(g_node_16k, 0, sizeof g_node_16k);
    setup_queue(NODE_VA, 0x587full, NODE_VA + 64u, 0x587full, 1);
    g_vm_class = (struct cs2_vm_class_out){
        .node_backing = CS_BACK_ANON, .queue_backing = CS_BACK_ANON,
        .node_vprot = CS_VPROT_UNCOMMITTED, .queue_vprot = CS_VPROT_COMMIT_RW,
        .node_view_flags = CS_VF_OWNER_CS2
    };
    cs2_probe_t1_with_io(12, 0x2f4, GUEST_CRASH, 8, NODE_VA, QUEUE_VA, 0x587full, 0,
                         STACK_VA, NODE_VA, 0x5880ull, QUEUE_VA, 1,
                         mock_read_mem, mock_query_page);
    /* Escalation USER_DISPATCH -> WINE_MESSAGE -> SECOND_CHANCE must keep faults==1 AND probe! */
    cs2_av_at(12, 0x2f4, CS_WINE_MESSAGE, GUEST_CRASH, 0, 8);
    cs2_av_at(12, 0x2f4, CS_SECOND_CHANCE, GUEST_CRASH, 0, 8);
    g_clock_ns = 113000000000ull;
    cs2_terminate(0xc0000005u);
    cs2_end_child(12, peb, 0xc0000005u);

    assert(cs2_snapshot_counts(12, &c));
    assert(c.faults == 1 && c.dropped == 0);
    assert(c.fault.source == CS_WINE_MESSAGE);
    assert(c.fault.diag.node_zero_scope == CS_ZERO_PAGE_16K);
    assert(c.fault.diag.vm_node_hits == 1 && c.fault.diag.vm_match_n == 1);
    assert(c.fault.diag.vm_matches[0].kind == CS_VM_DECOMMIT && c.fault.diag.vm_matches[0].tid == 0x310);
    assert(c.fault.diag.vm_matches[0].actor_role == CS_ROLE_GLOBPOOL && c.fault.diag.vm_matches[0].actor_idx == 7);
    assert(c.fault.diag.vm_matches[0].age_ms == 500u);
    capture_summary(&c, out, sizeof out);
    assert_privacy(out);
    assert(strstr(out, "evidence_class=decommit-uncommitted"));
    assert(strstr(out, "zero_scope=page-16k"));
    assert(strstr(out, "node_vprot=uncommitted"));
    assert(strstr(out, "vm_match pid=2d0 target=node kind=decommit"));
    assert(strstr(out, "role=globpool/7"));
    assert(strstr(out, "age_ms=500"));

    /* Test 5: Non-committed node_page (reserved/free) when node_link==99 MUST still print! */
    start_session(13, peb);
    g_clock_ns = 120000000000ull;
    g_node_page_state = 1; /* reserved (PROT_NONE) */
    g_vm_class = (struct cs2_vm_class_out){
        .node_backing = CS_BACK_ANON, .queue_backing = CS_BACK_ANON,
        .node_vprot = CS_VPROT_NOACCESS, .queue_vprot = CS_VPROT_COMMIT_RW,
        .node_view_flags = CS_VF_OWNER_CS2
    };
    cs2_probe_t1_with_io(13, 0x2f4, GUEST_CRASH, 8, NODE_VA, QUEUE_VA, 0x587full, 0,
                         STACK_VA, NODE_VA, 0x5880ull, QUEUE_VA, 1,
                         mock_read_mem, mock_query_page);
    cs2_terminate(0xc0000005u);
    cs2_end_child(13, peb, 0xc0000005u);
    assert(cs2_snapshot_counts(13, &c));
    assert(c.fault.node_link == 99 && c.fault.node_page == 1);
    capture_summary(&c, out, sizeof out);
    assert_privacy(out);
    assert(strstr(out, "null_link=unknown null_link_eq_queue=unknown null_node_page=reserved evidence_class=node-unmapped"));

    /* Test 6: ABA reuse detected via 8-hop queue walk + 4KB vs 16KB zeroing + transient zero. */
    start_session(14, peb);
    g_node_page_state = 0;
    memset(g_node_16k, 0, sizeof g_node_16k);
    /* Put live_head -> NODE_VA -> QUEUE_VA (ABA re-enqueue!), with non-zero in another 4KB subpage. */
    uintptr_t hnode = NODE_VA + 128u;
    write_u64(g_node_16k + (hnode & 16383u), NODE_VA);
    write_u64(g_node_16k + (NODE_VA & 16383u), QUEUE_VA);
    setup_queue(hnode, 0x5882ull, NODE_VA, 0x5883ull, 2);
    g_vm_class = (struct cs2_vm_class_out){
        .node_backing = CS_BACK_DONOR, .queue_backing = CS_BACK_DONOR,
        .node_vprot = CS_VPROT_COMMIT_RW, .queue_vprot = CS_VPROT_COMMIT_RW,
        .node_view_flags = CS_VF_OWNER_CS2 | CS_VF_SAME_VIEW
    };
    cs2_probe_t1_with_io(14, 0x2f4, GUEST_CRASH, 8, NODE_VA, QUEUE_VA, 0x587full, 0,
                         STACK_VA, NODE_VA, 0x5880ull, QUEUE_VA, 1,
                         mock_read_mem, mock_query_page);
    cs2_terminate(0xc0000005u);
    cs2_end_child(14, peb, 0xc0000005u);
    assert(cs2_snapshot_counts(14, &c));
    assert(c.fault.node_link == 1 && c.fault.link_eq_queue == 1);
    assert(c.fault.diag.walk_found_node == 1 && c.fault.diag.walk_reached_q == 1);
    capture_summary(&c, out, sizeof out);
    assert_privacy(out);
    assert(strstr(out, "evidence_class=aba-reuse"));
    assert(strstr(out, "walk_found_node=1"));
    assert(strstr(out, "node_back=donor"));

    /* Test 7: 4KB zero (other 4KB subpage non-zero) + dead-reclaim MADV_FREE attribution. */
    start_session(15, peb);
    memset(g_node_16k, 0, sizeof g_node_16k);
    /* Write non-zero into a different 4KB subpage of the same 16KB host page. */
    size_t sub_other = ((NODE_VA & 16383u) < 4096u) ? 4096u : 0u;
    write_u64(g_node_16k + sub_other, 0xdeadbeefcafebabeull);
    setup_queue(NODE_VA, 0x587full, NODE_VA + 64u, 0x587full, 1);
    cs2_vm_note(CS_VM_DEAD_RECLAIM, CS_VMSUB_NONE, NODE_VA & ~(uintptr_t)16383u, 16384u, (void *)0xdead0eb0ull, 0);
    g_vm_class = (struct cs2_vm_class_out){
        .node_backing = CS_BACK_ANON, .queue_backing = CS_BACK_ANON,
        .node_vprot = CS_VPROT_COMMIT_RW, .queue_vprot = CS_VPROT_COMMIT_RW,
        .node_view_flags = CS_VF_DEAD_ADVISED | CS_VF_OWNER_OTHER
    };
    cs2_probe_t1_with_io(15, 0x2f4, GUEST_CRASH, 8, NODE_VA, QUEUE_VA, 0x587full, 0,
                         STACK_VA, NODE_VA, 0x5880ull, QUEUE_VA, 1,
                         mock_read_mem, mock_query_page);
    cs2_terminate(0xc0000005u);
    cs2_end_child(15, peb, 0xc0000005u);
    assert(cs2_snapshot_counts(15, &c));
    assert(c.fault.diag.node_zero_scope == CS_ZERO_PAGE_4K);
    assert(c.fault.diag.vm_dead_reclaims == 1);
    capture_summary(&c, out, sizeof out);
    assert_privacy(out);
    assert(strstr(out, "evidence_class=vm-zero-reclaim"));
    assert(strstr(out, "zero_scope=page-4k"));
    assert(strstr(out, "dead_advised=1"));
    assert(strstr(out, "kind=dead-reclaim"));

    /* Test 8: Normal exit after handled first-chance AV leaves faults==0, signature=unknown. */
    start_session(16, peb);
    cs2_av_at(16, 0x2f4, CS_USER_DISPATCH, OTHER_SITE, 0, 0x100);
    cs2_terminate(0);
    cs2_end_child(16, peb, 0);
    assert(cs2_snapshot_counts(16, &c));
    assert(c.faults == 0 && c.user_av_seen == 1);
    capture_summary(&c, out, sizeof out);
    assert_privacy(out);
    assert(strstr(out, "result=normal") && strstr(out, "signature=unknown") && strstr(out, "fault_count=0"));

    /* Test 9: In-place field-only nulling vs transient push visibility vs tier0-candidate. */
    start_session(17, peb);
    g_node_page_state = 0;
    memset(g_node_16k, 0, sizeof g_node_16k);
    write_u64(g_node_16k + (NODE_VA & 16383u) + 8u, 0xabcdef0123456789ull);
    setup_queue(NODE_VA, 0x587full, NODE_VA + 64u, 0x587full, 1);
    g_vm_class = (struct cs2_vm_class_out){
        .node_backing = CS_BACK_ANON, .queue_backing = CS_BACK_ANON,
        .node_vprot = CS_VPROT_COMMIT_RW, .queue_vprot = CS_VPROT_COMMIT_RW,
        .node_view_flags = CS_VF_OWNER_CS2
    };
    g_reclaim_out = (struct cs2_reclaim_out){0};
    cs2_probe_t1_with_io(17, 0x2f4, GUEST_CRASH, 8, NODE_VA, QUEUE_VA, 0x587full, 0,
                         STACK_VA, NODE_VA, 0x5880ull, QUEUE_VA, 1,
                         mock_read_mem, mock_query_page);
    cs2_terminate(0xc0000005u);
    cs2_end_child(17, peb, 0xc0000005u);
    assert(cs2_snapshot_counts(17, &c));
    capture_summary(&c, out, sizeof out);
    assert_privacy(out);
    assert(strstr(out, "evidence_class=in-place-field-null"));

    start_session(18, peb);
    memset(g_node_16k, 0, sizeof g_node_16k);
    write_u64(g_node_16k + (NODE_VA & 16383u), QUEUE_VA);
    setup_queue(NODE_VA, 0x587full, NODE_VA, 0x587full, 0);
    cs2_probe_t1_with_io(18, 0x2f4, GUEST_CRASH, 8, NODE_VA, QUEUE_VA, 0x587full, 0,
                         STACK_VA, NODE_VA, 0x5880ull, QUEUE_VA, 1,
                         mock_read_mem, mock_query_page);
    cs2_terminate(0xc0000005u);
    cs2_end_child(18, peb, 0xc0000005u);
    assert(cs2_snapshot_counts(18, &c));
    capture_summary(&c, out, sizeof out);
    assert_privacy(out);
    assert(strstr(out, "evidence_class=transient-zero") && strstr(out, "zero_scope=link-nonzero"));

    /* tier0 PopItem has moved between builds. R9 is the node, R8 the queue,
     * R10 points to its tail. No render-specific frame offsets or RVA labels. */
    for (unsigned i = 0; i < 2; i++) {
        unsigned tok = 60 + i, rva = 0x56a0fu + i * 0x210u, fault_addr = i ? 16 : 8;
        start_session(tok, peb);
        build_synthetic_pe_vmeta(0, 0, 1);
        write_u64(g_pe_buf + 0x80 + 0x30, TIER_BASE);
        write_u64(g_pe_buf + 0x500, TIER_BASE + 0x600);
        write_u32(g_pe_buf + 0x800, rva - 0x100u);
        write_u32(g_pe_buf + 0x700, rva - 0x5cu);
        write_u32(g_pe_buf + 0x704, i ? rva : rva + 1u);
        memset(g_node_16k, 0, sizeof g_node_16k);
        setup_queue(NODE_VA, 0x4116, NODE_VA + 0x100, 0x4118, 2);
        cs2_probe_t0_segv(tok, 0x2f4, TIER_BASE + rva, fault_addr, QUEUE_VA, QUEUE_VA + 16, 0x4116, NODE_VA);
        cs2_probe_t1_with_io(tok, 0x2f4, TIER_BASE + rva, fault_addr, QUEUE_VA, QUEUE_VA + 16, 0x4116, 0,
                             STACK_VA, NODE_VA + 0x100, 0x4117, NODE_VA, 1, mock_read_mem, mock_query_page);
        cs2_av_at(tok, 0x2f4, CS_USER_DISPATCH, TIER_CRASH + 8, 1, 0);
        cs2_terminate(0xc0000005u);
        cs2_end_child(tok, peb, 0xc0000005u);
        assert(cs2_snapshot_counts(tok, &c));
        assert(c.fault.site.offset == rva && c.fault.node_link == 0);
        assert(c.fault.diag.t0_valid && c.fault.diag.t1_valid && c.fault.diag.reg_consistent == 1);
        assert(c.fault.diag.head_eq_node == 1 && c.fault.diag.queue_count == 2);
        assert(c.fault.diag.frame_intact == 99 && c.fault.diag.vmeta_fn_in_range == 1);
        capture_summary(&c, out, sizeof out);
        assert_privacy(out);
        assert(strstr(out, "signature=tier0-other-rva") && strstr(out, "null_node") && strstr(out, "null_queue"));
        assert(strstr(out, "vmeta_fault_minus_60=0 vmeta_fault_minus_5c=1"));
        assert(strstr(out, i ? "vmeta_fault=1" : "vmeta_fault=0") && !strstr(out, "vmeta_4a6e4"));
    }

    start_session(62, peb);
    cs2_probe_t0_segv(62, 0x2f4, GUEST_CRASH, 16, QUEUE_VA, QUEUE_VA + 16, 1, NODE_VA);
    cs2_probe_t0_segv(62, 0x2f4, TIER_CRASH, 16, QUEUE_VA, QUEUE_VA + 32, 1, NODE_VA);
    cs2_probe_t0_segv(62, 0x2f4, TIER_CRASH, 0x10000, QUEUE_VA, QUEUE_VA + 16, 1, NODE_VA);
    assert(cs2_snapshot_counts(62, &c) && c.user_av_seen == 0);

    start_session(19, peb);
    cs2_av_at(19, 0x2f4, CS_USER_DISPATCH, TIER_CRASH, 1, 0);
    cs2_terminate(0xc0000005u);
    cs2_end_child(19, peb, 0xc0000005u);
    assert(cs2_snapshot_counts(19, &c));
    capture_summary(&c, out, sizeof out);
    assert_privacy(out);
    assert(strstr(out, "signature=tier0-candidate") && strstr(out, "module=tier0.dll"));

    for (unsigned gap = 10; gap <= 20; gap += 10) {
        start_session(20 + gap, peb);
        cs2_av_at(20 + gap, 0x2f4, CS_USER_DISPATCH, TIER_CRASH, 1, 0);
        g_clock_ns += gap * 1000000000ull;
        cs2_av_at(20 + gap, 0x2f4, CS_USER_DISPATCH, TIER_CRASH, 1, 0);
        cs2_terminate(0xc0000005u);
        cs2_end_child(20 + gap, peb, 0xc0000005u);
        assert(cs2_snapshot_counts(20 + gap, &c));
        assert(c.faults == 1 && c.fault.ns == g_clock_ns);
        assert(!strcmp(crashSignature(&c), "tier0-candidate"));
    }
    start_session(50, peb);
    cs2_av_at(50, 0x2f4, CS_USER_DISPATCH, TIER_CRASH, 1, 0);
    g_clock_ns += 20000000000ull;
    cs2_terminate(0xc0000005u);
    cs2_end_child(50, peb, 0xc0000005u);
    assert(cs2_snapshot_counts(50, &c) && !c.faults);
    const unsigned *gate = NULL;
    assert(!unixcall_ios_cs2_av_gate(&gate) && gate && *gate == 0x2d0);
    cs2_arm(0);
    assert(!*gate);
    test_concurrent_claims(peb);
    assert(*gate == 0x2d0);

    puts("PASS cs2 refine offline (production cs2_crash.c + CS2CrashReport.h): "
         "repeat 10s/20s, stale, concurrent slots, isolation, bank-leak, merge, probe-preserve, render/tier0 T0+T1 vmeta, vm-ring, zero-scope, aba, privacy");
    return 0;
}
