/* Included by Winios.m after the snapshot and Metal layer declarations.
 * Main-thread consumption only. The ring contains numbers, never HWNDs,
 * coordinates, labels, strings from Wine, or references to graphics objects. */
#pragma once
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
        f->ns > c->term_ns || c->term_ns > c->exit_ns || c->term_ns - f->ns > 15000000000ull)
        return "unknown";
    if (f->site.image == CS_RENDER) return f->site.offset == 0x4a74e ? "render-candidate" : "render-other-rva";
    if (f->site.image == CS_TIER) return f->site.offset == 0x5693f ? "tier0-candidate" : "tier0-other-rva";
    return f->site.image == CS_OTHER_IMAGE ? "other-module" : "unknown";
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
    const char *module = f->site.image == CS_RENDER ? "rendersystemdx11.dll" :
        f->site.image == CS_TIER ? "tier0.dll" : f->site.image == CS_OTHER_IMAGE ? "other" : "unknown";
    char exception[16]="unknown", term[16]="unknown", offset[16]="unknown", version[32]="unknown";
    char code[16]="unknown", tso[80]="unknown", owner[16]="unknown";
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
    fprintf(stderr,"[cs2-crash] summary t=%.3f app=730 pid=%x result=%s status=%s exit_source=%s exit_t=%.3f "
            "watch=%s signature=%s module=%s rva=%s pe_stamp_size=%s historical_version=unknown previous_host_id=%s "
            "fault_source=%s exception_code=%s exception_tid=%s access=%s fault_t=%.3f fault_count=%u terminate_tid=%s "
            "terminate_t=%.3f owner_tid=%s boot_tid=%x thread_role=%s fex_tso=%s overwritten=%u "
            "missed=%u quiet=%u dropped=%u window_overflow=%u\n",
            r->t,c->pid,result,code,c->exit_seen?"wine-child":"unknown",crashTime(c->exit_ns,start),
            !haveStatus?"unknown":c->exit_seen && status==c->exit_code?"agrees":"unmatched",
            signature,module,offset,version,comparison,
            f->source==CS_WINE_MESSAGE?"wine-unhandled":f->source==CS_SECOND_CHANCE?"wine-second-chance":
            f->source==CS_USER_DISPATCH?"user-dispatch":"unknown",
            f->source?"0xC0000005":"unknown",
            exception,!f->source?"unknown":f->access==0?"read":f->access==1?"write":f->access==8?"execute":"unknown",
            crashTime(f->ns,start),c->faults,term,crashTime(c->term_ns,start),owner,c->boot,
            !f->tid?"unknown":f->tid==c->boot?"boot":"wine-worker",tso,
            crashHistory.count>CRASH_ROWS?crashHistory.count-CRASH_ROWS:0,
            crashHistory.missed,crashHistory.quiet,c->dropped,r->overflow);
    if (f->source) {
        const char *addr = f->low_addr==1?"low":f->low_addr==0?"other":"unknown";
        fprintf(stderr,"[cs2-crash] fault_detail pid=%x access_addr=%s", c->pid, addr);
        if (f->node_link != 99) {
            static const char *const pages[] = {"committed","reserved","free","unknown"};
            const char *page = f->node_page < 4 ? pages[f->node_page] : "unknown";
            fprintf(stderr," null_link=%s null_link_eq_queue=%s null_node_page=%s",
                    f->node_link==0?"0":f->node_link==1?"1":"unknown",
                    f->link_eq_queue==0?"0":f->link_eq_queue==1?"1":"unknown",
                    page);
        }
        fprintf(stderr,"\n");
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
