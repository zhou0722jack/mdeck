/* Included by Winios.m after the snapshot and Metal layer declarations.
 * Main-thread consumption only. The ring contains numbers, never HWNDs,
 * coordinates, labels, strings from Wine, or references to graphics objects. */
#pragma once
#include <limits.h>

struct crash_row {
    double t, maxMS, gap, first, shown, window, pressureTime, metalTime;
    unsigned owner, submits, bins[5], changes, destroyed, overflow, width, height;
    unsigned errors, nilTextures, setup, setupFail, released, warn, critical, warnings, epoch;
    double setupTime, releaseTime;
    int mode;
    int visible, minimized, closed, stalled, focus, capture, pressure, metalCode;
    long long avail, footprint, allocated, recommended;
    struct cs2_counts c;
};
enum { CRASH_ROWS = 25 };
static struct {
    uint64_t token;
    unsigned count, missed, quiet;
    double last, next;
    int reported, stalled;
    struct crash_row rows[CRASH_ROWS];
} crashHistory;

static double crashTime(uint64_t ns, double start) { return ns ? fmax(0,ns / 1e9 - start) : -1; }
static const char *crashSignature(const struct cs2_counts *c) {
    const struct cs2_fault *f = &c->fault;
    if (!c->exit_seen || c->exit_code != 0xc0000005 || c->faults != 1 || !f->tid ||
        c->term_tid != f->tid || c->term_code != c->exit_code ||
        f->ns > c->term_ns || c->term_ns > c->exit_ns || c->term_ns - f->ns > CS2_AV_WINDOW_NS)
        return "unknown";
    if (f->site.image == CS_RENDER) return f->site.offset == 0x4a74e ? "render-candidate" : "render-other-rva";
    if (f->site.image == CS_TIER) return f->site.offset == 0x5693f ? "tier0-candidate" : "tier0-other-rva";
    return f->site.image == CS_OTHER_IMAGE ? "other-module" : "unknown";
}

static const char *crashTri(unsigned v) { return v == 0 ? "0" : v == 1 ? "1" : "unknown"; }
static const char *crashPageName(unsigned v) {
    static const char *const pages[] = {"committed","reserved","free","unknown"};
    return v < 4 ? pages[v] : "unknown";
}
static const char *crashModuleName(unsigned img) {
    return img == CS_RENDER ? "rendersystemdx11.dll" :
           img == CS_TIER ? "tier0.dll" :
           img == CS_OTHER_IMAGE ? "other" : "unknown";
}
static const char *crashZeroScopeName(unsigned v) {
    switch (v) {
        case CS_ZERO_LINK_NZ: return "link-nonzero";
        case CS_ZERO_FIELD_ONLY: return "field-only";
        case CS_ZERO_LINE_64B: return "line-64b";
        case CS_ZERO_PAGE_4K: return "page-4k";
        case CS_ZERO_PAGE_16K: return "page-16k";
        case CS_ZERO_UNREADABLE: return "unreadable";
        default: return "unknown";
    }
}
static const char *crashBandName(unsigned v) {
    static const char *const names[] = {"unknown","low","low-4g","guest-heap","fex-heap","other"};
    return v < 6 ? names[v] : "unknown";
}
static const char *crashBackingName(unsigned v) {
    static const char *const names[] = {"unknown","no-view","anon","donor","swap-file","image","file-map","lock-busy"};
    return v < 8 ? names[v] : "unknown";
}
static const char *crashVprotName(unsigned v) {
    static const char *const names[] = {"unknown","uncommitted","commit-rw","commit-ro","commit-rx","guard","noaccess"};
    return v < 7 ? names[v] : "unknown";
}
static const char *crashPtrRelName(unsigned v) {
    static const char *const names[] = {"unknown","null","eq-queue","eq-node","eq-head","other","unreadable"};
    return v < 7 ? names[v] : "unknown";
}
static const char *crashCntRelName(unsigned v) {
    static const char *const names[] = {"unknown","same","ahead","behind","zero"};
    return v < 5 ? names[v] : "unknown";
}
static const char *crashDistName(unsigned v) {
    static const char *const names[] = {"unknown","same-line","same-4k","same-16k","same-64k","same-4m","far"};
    return v < 7 ? names[v] : "unknown";
}
static const char *crashVmKindName(unsigned v) {
    static const char *const names[] = {
        "none","commit","mem-reset","decommit","release","view-del",
        "swap-back","swap-rel","swap-punch","dead-reclaim","reclaim-zero"
    };
    return v < 11 ? names[v] : "unknown";
}
static const char *crashVmSubName(unsigned v) {
    static const char *const names[] = {"none","anon","donor","file","copyback","subpage"};
    return v < 6 ? names[v] : "unknown";
}
static const char *crashVmScopeName(unsigned v) {
    static const char *const names[] = {"host","cs2","other-proc"};
    return v < 3 ? names[v] : "unknown";
}
static const char *crashVmetaName(unsigned v) {
    static const char *const names[] = {"unchecked","absent","present","invalid"};
    return v < 4 ? names[v] : "unknown";
}
static const char *crashRoleFmt(unsigned role, unsigned idx, unsigned tid, unsigned boot,
                                char buf[24]) {
    if (role == CS_ROLE_GLOBPOOL) {
        if (idx < 16) snprintf(buf, 24, "globpool/%u", idx);
        else snprintf(buf, 24, "globpool");
        return buf;
    }
    if (role == CS_ROLE_BOOT) return "boot";
    if (role == CS_ROLE_RENDER) return "render";
    if (role == CS_ROLE_SHADER) {
        if (idx < 16) snprintf(buf, 24, "shader/%u", idx);
        else snprintf(buf, 24, "shader");
        return buf;
    }
    if (role == CS_ROLE_ASYNC_IO) {
        if (idx < 16) snprintf(buf, 24, "async-io/%u", idx);
        else snprintf(buf, 24, "async-io");
        return buf;
    }
    if (role == CS_ROLE_OTHER_PROC) return "other-proc";
    if (role == CS_ROLE_HOST) return "host";
    if (role == CS_ROLE_WORKER) return "wine-worker";
    if (!tid) return "unknown";
    return tid == boot ? "boot" : "wine-worker";
}

static const char *crashEvidenceClass(const struct cs2_fault *f) {
    const struct cs2_null_diag *d = &f->diag;
    if (!d->valid) return "none";
    int vm_node_decommit = 0, vm_node_reclaim = 0;
    for (unsigned i = 0; i < d->vm_match_n && i < CS2_VM_MATCH_MAX; i++) {
        if (d->vm_matches[i].target != 1) continue;
        unsigned k = d->vm_matches[i].kind;
        if (k == CS_VM_DECOMMIT || k == CS_VM_RELEASE || k == CS_VM_SWAP_PUNCH) vm_node_decommit = 1;
        if (k == CS_VM_MEM_RESET || k == CS_VM_DEAD_RECLAIM || k == CS_VM_SWAP_REL || k == CS_VM_RECLAIM_ZERO)
            vm_node_reclaim = 1;
    }
    if (d->node_vprot == CS_VPROT_UNCOMMITTED || vm_node_decommit) return "decommit-uncommitted";
    if ((d->node_view_flags & CS_VF_DEAD_ADVISED) || (d->reclaim_hit & 1u) || vm_node_reclaim)
        return "vm-zero-reclaim";
    if (f->node_page == 1 || f->node_page == 2) return "node-unmapped";
    if (d->queue_page == 1 || d->queue_page == 2 || d->reg_consistent == 0 || d->frame_intact == 0)
        return "queue-or-ctx-invalid";
    if ((d->head_eq_node == 1 && d->head_cnt_rel == CS_CNT_AHEAD) || d->walk_found_node)
        return "aba-reuse";
    if ((d->head_eq_node == 0 && d->head_cnt_rel == CS_CNT_AHEAD) ||
        (d->t0_valid && d->t0_head_eq_node == 0 && d->t0_head_cnt_rel == CS_CNT_AHEAD))
        return "concurrent-pop";
    if (f->node_link == 1 || (d->t0_valid && d->t0_node_link == 1))
        return "transient-zero";
    if (d->node_zero_scope == CS_ZERO_PAGE_4K || d->node_zero_scope == CS_ZERO_PAGE_16K)
        return "whole-page-zero";
    if (d->head_eq_node == 1 && d->head_cnt_rel == CS_CNT_SAME &&
        (d->node_zero_scope == CS_ZERO_FIELD_ONLY || d->node_zero_scope == CS_ZERO_LINE_64B))
        return "in-place-field-null";
    return "inconclusive";
}

static void crashPrint(const struct crash_row *r, double start, const char *kind) {
    const struct cs2_counts *c = &r->c;
    char owner[16]="unknown", stopped[16]="unknown";
    if (r->owner) snprintf(owner,sizeof owner,"%x",r->owner);
    if (c->last_stop) snprintf(stopped,sizeof stopped,"%x",c->last_stop);
    fprintf(stderr, "[cs2-crash] %s t=%.3f pid=%x state=%s owner_tid=%s visible=%d minimized=%d focus=%d capture=%d "
            "changes=%u destroyed=%u window_t=%.3f drawable=%ux%u submits=%u first_t=%.3f presented_t=%.3f "
            "bins=%u,%u,%u,%u,%u max_ms=%.2f gap_s=%.3f starts=%u stops=%u start_tid=%x start_t=%.3f "
            "stop_tid=%s stop_t=%.3f raised=%u handled=%u\n",
            kind,r->t,c->pid,r->closed ? "closed" : !r->submits ? "waiting" : r->stalled ? "stall" : "submitting",
            owner,r->visible,r->minimized,r->focus,r->capture,r->changes,r->destroyed,r->window,
            r->width,r->height,r->submits,r->first,r->shown,r->bins[0],r->bins[1],r->bins[2],r->bins[3],
            r->bins[4],r->maxMS,r->gap,c->starts,c->stops,c->last_start,crashTime(c->start_ns,start),
            stopped,crashTime(c->stop_ns,start),c->raised,c->handled);
    fprintf(stderr, "[cs2-crash] resources t=%.3f pid=%x host_free_mib=%lld footprint_mib=%lld metal_mib=%lld "
            "recommended_mib=%lld pressure=%d warn=%u critical=%u pressure_t=%.3f fg_setup=%u setup_fail=%u "
            "ui_warnings=%u fg_mode=%d epoch=%u setup_t=%.3f release=%u release_t=%.3f fg_nil=%u "
            "fg_errors=%u metal_code=%d error_t=%.3f gpu_commit=%u gpu_done=%u "
            "queue=%u peak=%u gpu_max_us=%u dxgi_queries=%u budget_mib=%d usage_mib=%d budget_t=%.3f "
            "buffer_nil=%u texture_nil=%u map_null=%u map_error=%u gpu_error=%u conflict=%u no_memory=%u "
            "commit_limit=%u resources=%u other=%u last_status=0x%08X\n",
            r->t,c->pid,r->avail,r->footprint,r->allocated,r->recommended,r->pressure,r->warn,r->critical,
            r->pressureTime,r->setup,r->setupFail,r->warnings,r->mode,r->epoch,r->setupTime,r->released,
            r->releaseTime,r->nilTextures,r->errors,r->metalCode,r->metalTime,
            c->committed,c->completed,c->committed-c->completed,c->peak,c->gpu_max_us,c->queries,
            c->queries ? (int)c->budget : -1,c->queries ? (int)c->usage : -1,crashTime(c->budget_ns,start),
            c->failed[CS_BUFFER],c->failed[CS_TEXTURE],c->failed[CS_MAP_NULL],c->failed[CS_MAP_ERROR],
            c->failed[CS_GPU_ERROR],c->failed[CS_CONFLICT],c->failed[CS_NO_MEMORY],c->failed[CS_COMMIT_LIMIT],
            c->failed[CS_RESOURCES],c->failed[CS_OTHER],c->status);
}

static void crashSummary(const struct crash_row *r, double start, int haveStatus, unsigned status) {
    const struct cs2_counts *c = &r->c;
    const struct cs2_fault *f = &c->fault;
    const char *result = !c->exit_seen ? "end-unknown" : !c->exit_code ? "normal" :
        c->exit_code == 0xc0000005 ? "av-exit" : "nonzero-exit";
    const char *module = crashModuleName(f->site.image);
    char exception[16]="unknown", term[16]="unknown", offset[16]="unknown", version[32]="unknown";
    char code[16]="unknown", tso[80]="unknown", owner[16]="unknown", rolebuf[24]="";
    if (r->owner) snprintf(owner,sizeof owner,"%x",r->owner);
    if (c->exit_seen) snprintf(code,sizeof code,"0x%08X",c->exit_code);
    if (f->tid) snprintf(exception,sizeof exception,"%x",f->tid);
    if (c->term_tid) snprintf(term,sizeof term,"%x",c->term_tid);
    if (f->site.image == CS_RENDER || f->site.image == CS_TIER) {
        snprintf(offset,sizeof offset,"0x%X",f->site.offset);
        if (f->site.stamp) snprintf(version,sizeof version,"%08X-%X",f->site.stamp,f->site.size);
    }
    if (c->tso) snprintf(tso,sizeof tso,"%u halfbar=%u vector=%u memcpyset=%u",c->tso&1,(c->tso>>1)&1,
                        (c->tso>>2)&1,(c->tso>>3)&1);
    const char *signature = haveStatus && status != c->exit_code ? "unknown" : crashSignature(c);
    /* Same host lifetime only. No historical PE IDs were supplied for the
     * original reports. Never promote an RVA match to a version match. */
    static struct cs2_site previous[CS_TIER+1];
    const char *comparison = "unknown";
    if (f->site.stamp && f->site.image >= CS_RENDER && f->site.image <= CS_TIER &&
        strcmp(signature,"unknown")) {
        struct cs2_site *prior = previous + f->site.image;
        if (prior->stamp) {
            if (prior->stamp != f->site.stamp || prior->size != f->site.size) {
                comparison = "different";
                signature = "different-version";
            } else comparison = "same-id";
        }
        *prior = f->site;
    }
    const char *trole = crashRoleFmt(f->role, f->role_idx, f->tid, c->boot, rolebuf);
    fprintf(stderr,"[cs2-crash] summary t=%.3f app=730 pid=%x result=%s status=%s exit_source=%s exit_t=%.3f "
            "watch=%s signature=%s module=%s rva=%s pe_stamp_size=%s historical_version=unknown previous_host_id=%s "
            "fault_source=%s exception_code=%s exception_tid=%s access=%s fault_t=%.3f fault_count=%u terminate_tid=%s "
            "terminate_t=%.3f owner_tid=%s boot_tid=%x thread_role=%s fex_tso=%s overwritten=%u "
            "missed=%u quiet=%u dropped=%u window_overflow=%u user_av=%u globpool=%u globpool_exits=%u nocopy_overflow=%u\n",
            r->t,c->pid,result,code,c->exit_seen?"wine-child":"unknown",crashTime(c->exit_ns,start),
            !haveStatus?"unknown":c->exit_seen && status==c->exit_code?"agrees":"unmatched",
            signature,module,offset,version,comparison,
            f->source==CS_WINE_MESSAGE?"wine-unhandled":f->source==CS_SECOND_CHANCE?"wine-second-chance":
            f->source==CS_USER_DISPATCH?"user-dispatch":"unknown",
            f->source?"0xC0000005":"unknown",
            exception,!f->source?"unknown":f->access==0?"read":f->access==1?"write":f->access==8?"execute":"unknown",
            crashTime(f->ns,start),c->faults,term,crashTime(c->term_ns,start),owner,c->boot,
            trole,tso,
            crashHistory.count>CRASH_ROWS?crashHistory.count-CRASH_ROWS:0,
            crashHistory.missed,crashHistory.quiet,c->dropped,r->overflow,
            c->user_av_seen,c->globpool_seen,c->globpool_exits,(unsigned)c->nocopy_overflow);
    if (f->source) {
        const char *addr = f->low_addr==1?"low":f->low_addr==0?"other":"unknown";
        fprintf(stderr,"[cs2-crash] fault_detail pid=%x access_addr=%s", c->pid, addr);
        if (f->diag.valid || f->node_page != 99 || f->node_link != 99) {
            fprintf(stderr," null_link=%s null_link_eq_queue=%s null_node_page=%s evidence_class=%s",
                    crashTri(f->node_link), crashTri(f->link_eq_queue),
                    crashPageName(f->node_page), crashEvidenceClass(f));
        }
        fprintf(stderr,"\n");
    }
    if (f->source && f->diag.valid) {
        const struct cs2_null_diag *d = &f->diag;
        char t0q[16]="unknown", t1q[16]="unknown", lnz[16]="unknown", pnz[16]="unknown", aln[16]="unknown";
        char crva[16]="unknown";
        if (d->t0_queue_count != INT32_MIN) snprintf(t0q, sizeof t0q, "%d", (int)d->t0_queue_count);
        if (d->queue_count != INT32_MIN) snprintf(t1q, sizeof t1q, "%d", (int)d->queue_count);
        if (d->node_line_nz != 99) snprintf(lnz, sizeof lnz, "%u", (unsigned)d->node_line_nz);
        if (d->node_page4k_nz != 0xFFFFu) snprintf(pnz, sizeof pnz, "%u", (unsigned)d->node_page4k_nz);
        if (d->node_align != 99) snprintf(aln, sizeof aln, "%u", (unsigned)d->node_align);
        if (d->caller.image == CS_RENDER || d->caller.image == CS_TIER)
            snprintf(crva, sizeof crva, "0x%X", d->caller.offset);

        fprintf(stderr,"[cs2-crash] null_node pid=%x probe_src=%u t0=%u t1=%u "
                "t0_link=%s t0_eq_q=%s t0_head_eq=%s t0_hcnt=%s+%u t0_qcnt=%s "
                "link=%s eq_q=%s eq_head=%s item=%s zero_scope=%s line_nz=%s p4k_nz=%s align=%s rel_q=%s "
                "node_page=%s node_band=%s node_back=%s node_vprot=%s dead_advised=%u view_flags=0x%02x "
                "reclaim_hit=%u reclaim_total=%u reclaim_guest=%u reclaim_fex=%u\n",
                c->pid, (unsigned)d->probe_src, (unsigned)d->t0_valid, (unsigned)d->t1_valid,
                crashTri(d->t0_node_link), crashTri(d->t0_link_eq_queue), crashTri(d->t0_head_eq_node),
                crashCntRelName(d->t0_head_cnt_rel), (unsigned)d->t0_head_cnt_delta, t0q,
                crashTri(f->node_link), crashTri(f->link_eq_queue), crashTri(d->link_eq_live_head),
                crashTri(d->node_item), crashZeroScopeName(d->node_zero_scope), lnz, pnz, aln,
                crashDistName(d->node_rel_queue), crashPageName(f->node_page),
                crashBandName(d->node_band), crashBackingName(d->node_backing),
                crashVprotName(d->node_vprot), (d->node_view_flags & CS_VF_DEAD_ADVISED) ? 1u : 0u,
                (unsigned)d->node_view_flags, (unsigned)d->reclaim_hit, d->reclaim_total,
                d->reclaim_guest_n, d->reclaim_fex_n);

        fprintf(stderr,"[cs2-crash] null_queue pid=%x q_page=%s q_band=%s q_back=%s q_vprot=%s "
                "head_eq_node=%s tail_eq_node=%s head_eq_tail=%s head_cnt=%s+%u tail_cnt=%s qcnt=%s "
                "live_head_link=%s live_tail_link=%s walk_hops=%u walk_found_node=%u walk_found_null=%u walk_reached_q=%u "
                "caller_mod=%s caller_rva=%s frame_intact=%s reg_ok=%s "
                "vmeta=%s vmeta_entries=%u vmeta_fn_range=%s vmeta_loads=0x%02x %s=%s %s=%s%s\n",
                c->pid, crashPageName(d->queue_page), crashBandName(d->queue_band),
                crashBackingName(d->queue_backing), crashVprotName(d->queue_vprot),
                crashTri(d->head_eq_node), crashTri(d->tail_eq_node), crashTri(d->head_eq_tail),
                crashCntRelName(d->head_cnt_rel), (unsigned)d->head_cnt_delta,
                crashCntRelName(d->tail_cnt_rel), t1q,
                crashPtrRelName(d->live_head_link), crashPtrRelName(d->live_tail_link),
                (unsigned)d->walk_hops, (unsigned)d->walk_found_node,
                (unsigned)d->walk_found_null, (unsigned)d->walk_reached_q,
                crashModuleName(d->caller.image), crva,
                crashTri(d->frame_intact), crashTri(d->reg_consistent),
                crashVmetaName(d->vmeta_status), d->vmeta_entries, crashTri(d->vmeta_fn_in_range),
                (unsigned)d->vmeta_loads_mask,
                f->site.image == CS_TIER ? "vmeta_fault_minus_60" : "vmeta_4a6e4",
                d->vmeta_status == 2 ? crashTri((d->vmeta_loads_mask >> 3) & 1u) : "unknown",
                f->site.image == CS_TIER ? "vmeta_fault_minus_5c" : "vmeta_4a6e8",
                d->vmeta_status == 2 ? crashTri((d->vmeta_loads_mask >> 4) & 1u) : "unknown",
                f->site.image != CS_TIER ? "" : d->vmeta_status != 2 ? " vmeta_fault=unknown" :
                (d->vmeta_loads_mask & (1u << 6)) ? " vmeta_fault=1" : " vmeta_fault=0");

        fprintf(stderr,"[cs2-crash] vm_history pid=%x ring_total=%u node_hits=%u queue_hits=%u "
                "decommits=%u releases=%u mem_resets=%u dead_reclaims=%u swap_rels=%u\n",
                c->pid, d->vm_ring_total, d->vm_node_hits, d->vm_queue_hits,
                d->vm_decommits, d->vm_releases, d->vm_mem_resets, d->vm_dead_reclaims, d->vm_swap_rels);

        for (unsigned i = 0; i < d->vm_match_n && i < CS2_VM_MATCH_MAX; i++) {
            const struct cs2_vm_match *m = &d->vm_matches[i];
            char mrole[24] = "";
            fprintf(stderr,"[cs2-crash] vm_match pid=%x target=%s kind=%s sub=%s scope=%s tid=%x "
                    "role=%s same_tid=%u match=%s age_ms=%u size_kb=%u\n",
                    c->pid, m->target == 1 ? "node" : "queue",
                    crashVmKindName(m->kind), crashVmSubName(m->sub), crashVmScopeName(m->scope),
                    m->tid, crashRoleFmt(m->actor_role, m->actor_idx, m->tid, c->boot, mrole),
                    (unsigned)m->same_tid, m->exact_16k == 2 ? "exact" : "page-16k",
                    m->age_ms, m->size_kb);
        }

        if (d->peers_valid) {
            fprintf(stderr,"[cs2-crash] peers pid=%x checked=%u running=%u in_render=%u in_pop_fn=%u "
                    "hold_node=%u hold_queue=%u matches=%u\n",
                    c->pid, (unsigned)d->peers_checked, (unsigned)d->peers_running,
                    (unsigned)d->peers_in_render, (unsigned)d->peers_in_pop_fn,
                    (unsigned)d->peers_hold_node, (unsigned)d->peers_hold_queue,
                    (unsigned)d->peer_match_n);
            for (unsigned i = 0; i < d->peer_match_n && i < CS2_PEER_MATCH_MAX; i++) {
                const struct cs2_peer_match *pm = &d->peer_matches[i];
                char prole[24] = "", prva[16] = "unknown";
                if (pm->image == CS_RENDER || pm->image == CS_TIER)
                    snprintf(prva, sizeof prva, "0x%X", pm->rva);
                fprintf(stderr,"[cs2-crash] peer_thread pid=%x tid=%x role=%s run=%s flags=0x%02x mod=%s rva=%s\n",
                        c->pid, pm->tid, crashRoleFmt(pm->role, pm->role_idx, pm->tid, c->boot, prole),
                        pm->run_state == 1 ? "running" : pm->run_state == 2 ? "waiting" : "other",
                        (unsigned)pm->flags, crashModuleName(pm->image), prva);
            }
        }
    }
    static const char *const names[CS_FAILURES] = {"buffer_nil","texture_nil","map_null","map_error","gpu_error",
        "conflict","no_memory","commit_limit","resources","other"};
    unsigned mask = 0;
    for (;;) {
        int next = -1;
        for (int i = 0; i < CS_FAILURES; i++)
            if (!(mask & (1u<<i)) && c->last[i] && (next < 0 || c->last[i]<c->last[next])) next=i;
        if (next < 0) break;
        mask |= 1u<<next;
        fprintf(stderr,"[cs2-crash] last_failure pid=%x kind=%s total=%u last_t=%.3f\n",
                c->pid,names[next],c->failed[next],crashTime(c->last[next],start));
    }
}

#ifndef CS2_REPORT_NO_OBJC
static void crashSample(uint64_t token, const struct cs2_snapshot *s, double now, int stalled,
                        int final, int haveStatus, unsigned status) {
    if (crashHistory.token != token) {
        memset(&crashHistory,0,sizeof crashHistory);
        crashHistory.token = token;
    }
    if (crashHistory.reported) return;
    struct cs2_counts c;
    if (!cs2_snapshot_counts(token,&c) || (s->target.pid && s->target.pid != c.pid)) return;
    double t = now - s->start;
    if (!crashHistory.count)
        fprintf(stderr,"[cs2-crash] enabled=1 app=730 session=%llu pid=%x source=wine-child t=%.3f\n",
                (unsigned long long)token,c.pid,t);
    if (crashHistory.count && t-crashHistory.last >= 2) crashHistory.missed += (unsigned)(t-crashHistory.last)-1;
    crashHistory.last = t;
    struct crash_row *r = &crashHistory.rows[crashHistory.count++ % CRASH_ROWS];
    *r = (struct crash_row){ .t=t, .c=c, .owner=s->target.tid, .first=diagTime(s->firstFrame,s->start),
        .shown=diagTime(s->firstPresented,s->start), .submits=s->submits, .maxMS=s->maxGap,
        .gap=s->submits?now-s->lastSubmit:-1, .window=diagTime(s->lastWindow,s->start), .changes=s->changes,
        .destroyed=s->destroyed, .overflow=s->overflow, .width=s->width, .height=s->height,
        .visible=s->target.hwnd?s->target.visible:-1, .minimized=s->target.hwnd?s->target.minimized:-1,
        .closed=s->closed, .stalled=stalled, .focus=atomic_load(&crashFocus), .capture=atomic_load(&crashCapture),
        .pressure=s->pressure, .warn=s->pressureWarn, .critical=s->pressureCritical,
        .pressureTime=diagTime(s->lastPressure,s->start), .metalTime=diagTime(s->lastError,s->start),
        .warnings=s->warnings, .epoch=s->epoch, .mode=s->mode,
        .setupTime=diagTime(s->lastSetup,s->start), .releaseTime=diagTime(s->lastRelease,s->start),
        .setup=s->setups, .setupFail=s->failed, .released=s->memory+s->idle+s->modeChanges+s->replaced,
        .nilTextures=s->textureNil, .errors=s->errors, .metalCode=s->metalCode,
        .avail=(long long)(os_proc_available_memory()>>20), .footprint=-1, .allocated=-1, .recommended=-1 };
    memcpy(r->bins,s->gaps,sizeof r->bins);
    task_vm_info_data_t info;
    mach_msg_type_number_t n = TASK_VM_INFO_COUNT;
    if (task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&info, &n)==KERN_SUCCESS &&
        n>=TASK_VM_INFO_REV1_COUNT) r->footprint=info.phys_footprint>>20;
    if (s->target.hwnd && !s->closed) {
        MadeiraWindowMetalLayer *layer = (id)g_metal_layers[@(s->target.hwnd)];
        if ([layer isKindOfClass:MadeiraWindowMetalLayer.class] && layer.diagnosticSession==token && layer.device) {
            r->allocated=layer.device.currentAllocatedSize>>20;
            r->recommended=layer.device.recommendedMaxWorkingSetSize>>20;
        }
    }
    if (!final && !c.exit_seen) {
        if (t >= crashHistory.next || stalled != crashHistory.stalled) {
            crashPrint(r,s->start,stalled?"stall":crashHistory.stalled?"resumed":"heartbeat");
            crashHistory.next=t+5;
            crashHistory.stalled=stalled;
        } else crashHistory.quiet++;
        return;
    }
    crashHistory.reported=1;
    if (c.exit_seen && c.exit_code) {
        unsigned begin = crashHistory.count>CRASH_ROWS ? crashHistory.count-CRASH_ROWS : 0;
        for (unsigned i = begin; i < crashHistory.count; i++) {
            const struct crash_row *row = &crashHistory.rows[i%CRASH_ROWS];
            if (t-row->t<=25) crashPrint(row,s->start,"history");
        }
    } else crashPrint(r,s->start,"final");
    crashSummary(r,s->start,haveStatus,status);
}
#endif
