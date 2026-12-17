#!/usr/bin/env python3
"""Actions-only: actual classification ABI, producer RAII and native lifecycle.
Fixtures never run Wine or pause application threads.
"""
from pathlib import Path
import os
import re
import shutil
import subprocess
import tempfile

assert os.environ.get('GITHUB_ACTIONS')=='true','Run this check in GitHub Actions'
root=Path(__file__).resolve().parents[2]
patches=root/'build/fex-patches'

core=r'''
#include "steam_compile_reason_abi.h"
#include <assert.h>
#include <stdlib.h>
#include <stdio.h>
#include <pthread.h>
static struct sr_bridge *b;
static struct sr_fingerprint bytes(unsigned value) {
 struct sr_fingerprint f=sr_fingerprint_init();uint8_t code[]={0x90,(uint8_t)value};
 sr_fingerprint_block(&f,0x10000);sr_fingerprint_inst(&f,0x10000,code,2);return f;
}
static struct sr_ticket begin(void){return sr_begin(b,1,0xe8,0x23c,1);}
static struct sr_key key={.instance=1,.owner=5,.rip=0x10000};
static void note(struct sr_key k,struct sr_fingerprint f,uint64_t gen){assert(sr_finish(b,begin(),k,f,gen,SR_GENERATED,100));}
static void* writer(void* arg) {
 uintptr_t n=(uintptr_t)arg;
 for(unsigned i=0;i<10000;i++) {
  struct sr_key k={.instance=1,.owner=100+n,.rip=0x10000+i*16};
  sr_finish(b,sr_begin(b,1,0xe8,(unsigned)n+4,1),k,bytes(i),10,SR_GENERATED,100);
 }
 return NULL;
}
int main(void){
 b=calloc(1,sizeof(*b));assert(b);b->active_epoch=1;
 assert(!sr_begin(b,0,1,1,1).epoch);
 note(key,bytes(1),10);assert(b->kind[SR_FIRST].count==1);
 note(key,bytes(1),10);assert(b->kind[SR_SAME_GENERATION].count==1);
 note(key,bytes(1),11);assert(b->kind[SR_NEW_GENERATION].count==1);
 note(key,bytes(2),11);assert(b->kind[SR_CHANGED].count==1);
 note(key,bytes(3),12);assert(b->kind[SR_CHANGED].count==2);
 struct sr_fingerprint shape=bytes(3);sr_fingerprint_block(&shape,0x10002);
 note(key,shape,13);assert(b->shape_changed==1&&b->kind[SR_UNKNOWN].count==1);
 note(key,shape,14);assert(b->kind[SR_NEW_GENERATION].count==2);
 // Distinct manager/instance/mode/MaxInst can never alias the reason history.
 struct sr_key other=key;other.owner++;note(other,bytes(3),10);
 other=key;other.mode=1;note(other,bytes(3),10);
 other=key;other.max_inst=1;note(other,bytes(3),10);
 assert(sr_finish(b,sr_begin(b,2,0xe8,0x23c,2),key,bytes(3),10,SR_GENERATED,100));
 assert(b->kind[SR_FIRST].count==5);
 // No record of a successful generation for a race, failure or delivery.
 uint64_t history=b->history_used;
 for(unsigned outcome=SR_RACED;outcome<SR_OUTCOMES;outcome++)assert(sr_finish(b,begin(),key,bytes(9),99,outcome,100));
 assert(b->history_used==history);
 struct sr_ticket old=begin(),newer=begin();
 assert(sr_finish(b,newer,key,shape,15,SR_GENERATED,100));
 assert(sr_finish(b,old,key,bytes(0),16,SR_GENERATED,100));assert(b->out_of_order==1);
 // Late old completions must not overwrite the newer fingerprint baseline.
 note(key,shape,16);assert(b->kind[SR_NEW_GENERATION].count==4);
 uint64_t attempts=b->attempts;
 old=begin();b->active_epoch=0;assert(!sr_finish(b,old,key,bytes(0),99,SR_GENERATED,100));
 b->active_epoch=2;assert(!sr_finish(b,old,key,bytes(0),99,SR_GENERATED,100)&&b->attempts==attempts);
 note(key,bytes(1),10);assert(b->kind[SR_FIRST].count==6); // new window, not lifetime first
 assert(sr_lock(b));assert(!sr_finish(b,begin(),key,bytes(1),10,SR_GENERATED,100));sr_unlock(b);assert(b->dropped==1);
 struct sr_fingerprint bad=bytes(1);bad.invalid=1;note(key,bad,10);assert(b->missing_fingerprint==1);
 note(key,bytes(1),0);assert(b->missing_generation==1);
 struct sr_fingerprint limit=sr_fingerprint_init();uint8_t inst[15]={0};
 for(unsigned i=0;i<2000;i++)sr_fingerprint_inst(&limit,0x10000+i*15,inst,15);
 assert(limit.invalid&&limit.bytes<=SR_MAX_BYTES);
 limit=sr_fingerprint_init();sr_fingerprint_inst(&limit,UINT64_MAX,inst,1);assert(limit.invalid);
 // Force a bounded probe collision without billions of collision-search iterations.
 memset(b,0,sizeof(*b));b->active_epoch=3;
 struct sr_ticket t=begin();struct sr_instance *bank=sr_instance_for(b,t);
 for(unsigned j=0;j<SR_PROBES;j++) {
  struct sr_history *h=&b->history[bank->offset+sr_probe(key,bank->capacity,j)];
  h->epoch=t.epoch;h->key=key;h->key.owner++;h->generation=10;
 }
 bank->history_used=SR_PROBES;b->history_used=SR_PROBES;
 note(key,bytes(1),10);
 assert(b->history_full==1&&bank->probe_exhausted==1&&!bank->capacity_exhausted);
 assert(b->unknown[SR_HISTORY_FULL]==1&&bank->unknown[SR_HISTORY_FULL]==1);
 for(unsigned j=0;j<SR_PROBES;j++)assert(b->history[bank->offset+sr_probe(key,bank->capacity,j)].key.owner==key.owner+1);
 b->history[bank->offset+sr_probe(key,bank->capacity,0)].epoch=0;
 note(key,bytes(1),10);note(key,bytes(1),11);assert(b->kind[SR_NEW_GENERATION].count==1);
 // Every recorded generated event reconciles to one exclusive classification.
 uint64_t sum=0;for(unsigned i=0;i<SR_KINDS;i++)sum+=b->kind[i].count;
 assert(sum==b->outcome[SR_GENERATED]&&sum==b->classified);
 b->attempts=SR_MAX_COMPLETIONS;assert(!sr_finish(b,begin(),key,bytes(1),1,SR_GENERATED,100));
 // Shared history uses try-locks under concurrent compilers, no waiting.
 memset(b,0,sizeof(*b));b->active_epoch=4;
 pthread_t workers[4];for(uintptr_t i=0;i<4;i++)assert(!pthread_create(&workers[i],NULL,writer,(void*)i));
 for(unsigned i=0;i<4;i++)pthread_join(workers[i],NULL);
 sum=0;for(unsigned i=0;i<SR_KINDS;i++)sum+=b->kind[i].count;
 assert(sum==b->classified&&sum==b->attempts&&b->attempts+b->dropped==40000);
 // Early ordinary startup overflows only its own bank. Later CEF must retain
 // >99% classification coverage in EVERY 50k-event interval, not just overall.
 memset(b,0,sizeof(*b));b->active_epoch=5;
 for(unsigned i=0;i<20000;i++){struct sr_key k=key;k.rip+=i*16;note(k,bytes(i),10);}
 assert(b->instances[0].unknown[SR_HISTORY_FULL]>0);
 uint64_t unknown_before=0;
 for(unsigned i=0;i<350000;i++) {
  struct sr_key k=key;k.rip+=i*16;
  struct sr_ticket cef=sr_begin(b,3,0xe8,0x23c,1);cef.cef=1;
  assert(sr_finish(b,cef,k,bytes(i),20,SR_GENERATED,100));
  if((i+1)%50000==0) {
   uint64_t unknown_now=b->instances[SR_ORDINARY_INSTANCES].kind[SR_UNKNOWN].count;
   assert(unknown_now-unknown_before<500);unknown_before=unknown_now;
  }
 }
 bank=&b->instances[SR_ORDINARY_INSTANCES];
 assert(bank->cef&&bank->instance==3&&bank->capacity==SR_CEF_HISTORY&&bank->history_used>346500);
 assert(bank->offset>=SR_ORDINARY_INSTANCES*SR_ORDINARY_HISTORY);
 assert(!bank->capacity_exhausted);
 for(unsigned i=0;i<20000;i++) {
  struct sr_key k=key;k.rip+=i*16;struct sr_ticket cef=sr_begin(b,3,0xe8,0x23c,1);cef.cef=1;
  assert(sr_finish(b,cef,k,bytes(i),21,SR_GENERATED,100));
 }
 assert(bank->kind[SR_NEW_GENERATION].count>19800);
 // Exhaust ordinary instance slots; neither reserved CEF bank is consumed.
 memset(b,0,sizeof(*b));b->active_epoch=6;
 for(unsigned i=1;i<=SR_ORDINARY_INSTANCES+1;i++)
  assert(sr_finish(b,sr_begin(b,i,0xa8,i,1),key,bytes(1),10,SR_GENERATED,100));
 assert(b->instance_overflow==1&&b->unknown[SR_INSTANCE_OVERFLOW]==1);
 for(unsigned i=0;i<SR_CEF_INSTANCES+1;i++) {
  struct sr_ticket cef=sr_begin(b,100+i,0xe8,1,1);cef.cef=1;
  assert(sr_finish(b,cef,key,bytes(1),10,SR_GENERATED,100));
 }
 assert(b->instance_overflow==2&&b->kind[SR_FIRST].count==SR_INSTANCES);
 // Exclusive timing, actual generation high-water and bounded buffer events.
 memset(b,0,sizeof(*b));b->active_epoch=7;
 struct sr_timing timing={{1,2,3,4,5,6,7}};
 assert(sr_finish_detail(b,begin(),key,bytes(1),55,SR_GENERATED,28,&timing,(struct sr_output){0x100000000,4096,8192}));
 assert(sr_finish_detail(b,begin(),key,bytes(1),55,SR_GENERATED,28,&timing,(struct sr_output){0x100000000,2048,8192}));
 sum=0;for(unsigned i=0;i<SR_STAGES;i++)sum+=b->stages[i].ticks;
 assert(sum==b->total.ticks&&sum==56&&b->instances[0].total.ticks==56);
 assert(b->generations[0].output.used==4096&&b->generations[0].kind[SR_SAME_GENERATION].count==1);
 struct sr_buffer_event e={.epoch=7,.instance=1,.owner=5,.reason=SR_BUFFER_CAPACITY,.previous=55,.generation=56,.old_used=4096,.requested=5000};
 sr_buffer_record(b,e);assert(b->buffer_count==1&&b->buffers[0].previous==55&&b->buffers[0].requested==5000);
 assert(sr_lock(b));sr_buffer_record(b,e);sr_unlock(b);assert(b->buffer_dropped==1);
 for(unsigned i=1;i<SR_BUFFER_EVENTS+1;i++)sr_buffer_record(b,e);
 assert(b->buffer_count==SR_BUFFER_EVENTS&&b->buffer_overflow==1);
 b->active_epoch=8;sr_buffer_record(b,e);assert(b->buffer_count==SR_BUFFER_EVENTS);
   // Quantile upper bounds: zero, exact powers, just above, saturation, merge.
  const uint64_t values[]={0,1,2,3,4,5,UINT64_C(1)<<23,(UINT64_C(1)<<23)+1,UINT64_MAX};
  for(unsigned q=0;q<sizeof(values)/sizeof(values[0]);q++) {
    struct sr_metric m={0};sr_add(&m,values[q]);assert(sr_metric_p95_ticks(&m)==values[q]);
  }
  struct sr_metric q={0},quantile_tail={0};for(unsigned i=0;i<95;i++)sr_add(&q,3);
  for(unsigned i=0;i<5;i++)sr_add(&quantile_tail,100);sr_metric_merge(&q,&quantile_tail);
  assert(sr_metric_p95_ticks(&q)==4&&q.count==100);
  struct sr_metric huge={0};huge.count=UINT64_MAX;huge.quantile[SR_QUANTILE_BUCKETS-1]=UINT64_MAX;huge.max_ticks=UINT64_MAX;
  assert(sr_metric_p95_ticks(&huge)==UINT64_MAX);
// Frontend is nested in decode_ir, independent of generation classification.
 memset(b,0,sizeof(*b));b->active_epoch=9;
 struct sr_frontend ir={0};ir.calls=ir.returned=1;
 sr_add(&ir.phases[SR_IR_BUILD],12);sr_add(&ir.phases[SR_IR_PASSES],8);
 sr_add(&ir.passes[SR_PASS_X87],6);
 sr_storage_add(&ir.capacity[SR_CAP_DFE_SEEN],0,16,4,12);
 sr_storage_add(&ir.capacity[SR_CAP_DFE_SEEN],16,16,4,8);
 sr_work_add(&ir.scans[SR_SCAN_DFE_POP],12);sr_add(&ir.aux[SR_AUX_DFE_INIT],3);
 ir.detail_samples[SR_PASS_DFE]=1;
 ir.ra.eligible=65;ir.ra.sampled=2;ir.ra.returned=1;
 sr_add(&ir.ra.total,3);sr_add(&ir.ra.total,4);
 sr_add(&ir.ra.phases[SR_RA_CHECK],2);sr_add(&ir.ra.phases[SR_RA_FORWARD],5);
 sr_work_add(&ir.ra.reverse_nodes,10);sr_work_add(&ir.ra.reverse_nodes,20);
 sr_work_add(&ir.ra.spilled_blocks,1);sr_work_add(&ir.ra.spilled_blocks,0);
 sr_work_add(&ir.ra.spill_requests,2);sr_work_add(&ir.ra.spills,1);
 sr_work_add(&ir.ra.fill_requests,3);sr_work_add(&ir.ra.fills,2);sr_work_add(&ir.ra.remats,1);
 sr_work_add(&ir.ra.next_use_nodes,4);sr_work_add(&ir.ra.merge_attempts,3);sr_work_add(&ir.ra.merge_successes,1);
 sr_add(&ir.ra.next_uses,1);sr_add(&ir.ra.next_uses,2);ir.ra.next_use_returned=1;
 sr_work_add(&ir.decoded_instructions,7);sr_work_add(&ir.decoded_blocks,2);
 sr_work_add(&ir.ssa_before,100);sr_work_add(&ir.ssa_after,120);
 sr_work_add(&ir.pass_ssa_in[SR_PASS_X87],100);sr_work_add(&ir.pass_ssa_out[SR_PASS_X87],120);
 struct sr_timing ir_time={0};ir_time.ticks[SR_DECODE_IR]=20;
 struct sr_ticket cef=begin();cef.cef=1;
 assert(sr_finish_full(b,cef,key,bytes(1),55,SR_RACED,20,&ir_time,(struct sr_output){0},&ir));
 assert(sr_finish_full(b,sr_begin(b,2,0xa8,0xac,1),key,bytes(1),55,SR_FAILED,20,&ir_time,(struct sr_output){0},&ir));
 sum=0;for(unsigned i=0;i<SR_IR_PHASES;i++)sum+=b->frontend.phases[i].ticks;
 assert(sum==b->stages[SR_DECODE_IR].ticks&&sum==40&&b->frontend.calls==2);
 assert(b->frontend.passes[SR_PASS_X87].ticks==12&&b->frontend.passes[SR_PASS_X87].max_ticks==6);
 assert(b->frontend.decoded_instructions.total==14&&b->frontend.decoded_instructions.max==7);
 assert(b->instances[SR_ORDINARY_INSTANCES].frontend.calls==1&&b->instances[0].frontend.calls==1);
 assert(!b->classified&&b->frontend.ssa_after.count==2);
 struct sr_ticket stale=begin();b->active_epoch=10;
 assert(!sr_finish_full(b,stale,key,bytes(1),55,SR_FAILED,20,&ir_time,(struct sr_output){0},&ir));
 assert(b->frontend.calls==2);
 assert(b->frontend.capacity[SR_CAP_DFE_SEEN].growths==2&&b->frontend.capacity[SR_CAP_DFE_SEEN].growth_bytes==128);
 assert(b->frontend.capacity[SR_CAP_DFE_SEEN].reused==2&&b->frontend.capacity[SR_CAP_DFE_SEEN].used_max==12);
 assert(b->frontend.scans[SR_SCAN_DFE_POP].total==24&&b->frontend.detail_samples[SR_PASS_DFE]==2);
 assert(b->frontend.aux[SR_AUX_DFE_INIT].count==2&&sr_metric_p95_ticks(&b->frontend.aux[SR_AUX_DFE_INIT])==3);
 assert(b->frontend.ra.eligible==130&&b->frontend.ra.sampled==4&&b->frontend.ra.returned==2);
 assert(b->frontend.ra.total.ticks==14&&b->frontend.ra.total.max_ticks==4);
 assert(b->frontend.ra.reverse_nodes.total==60&&b->frontend.ra.reverse_nodes.max==20);
 assert(b->instances[SR_ORDINARY_INSTANCES].frontend.ra.eligible==65);
 assert(b->frontend.ra.spilled_blocks.total==2&&b->frontend.ra.spilled_blocks.max==1&&b->frontend.ra.spilled_blocks.count==4);
 assert(b->frontend.ra.spill_requests.total==4&&b->frontend.ra.spills.total==2);
 assert(b->frontend.ra.fill_requests.total==6&&b->frontend.ra.fills.total==4&&b->frontend.ra.remats.total==2);
 assert(b->frontend.ra.next_use_nodes.total==8&&b->frontend.ra.merge_attempts.total==6&&b->frontend.ra.merge_successes.total==2);
 assert(b->frontend.ra.next_uses.count==4&&b->frontend.ra.next_uses.ticks==6&&b->frontend.ra.next_uses.max_ticks==2&&b->frontend.ra.next_use_returned==2);
 assert(b->instances[SR_ORDINARY_INSTANCES].frontend.ra.next_uses.count==2);
 assert(b->instances[0].frontend.ra.spills.total==1);
 free(b);puts("PASS compile classification: first/changed/new-generation/same-generation, shape uncertainty, instance/owner/mode isolation, failed/raced/delivery exclusion, epoch cancellation, bounded overflow, concurrent reconciliation");
}
'''

producer=r'''
#include <cassert>
#include <cstdlib>
#include <cstdio>
#include <cstdint>
#include <cstring>
#include "steam_compile_reason_abi.h"
#include <vector>
#define _WIN32 1
#define FEX_IOS_HOST 1
#include "SteamCompileReason.h"
#undef _WIN32
alignas(16) static uint64_t teb[32]{};
extern "C" uint64_t mdeck_steam_probe_teb(){return (uintptr_t)teb;}
int main(){
 using namespace FEXCore::CompileReason;
 auto* b=(sr_bridge*)calloc(1,sizeof(sr_bridge));assert(b);
 b->magic=SR_MAGIC;b->bytes=sizeof(*b);b->frequency=24000000;b->active_epoch=7;
 teb[0x40/8]=0xe8;teb[0x48/8]=0x23c;
 Initialize(nullptr,1);Initialize("junk",1);Initialize("fffffffffffffffff",1);assert(!Bridge);
 char pointer[32];snprintf(pointer,sizeof(pointer),"%llx",(unsigned long long)(uintptr_t)b);
 const char16_t cef[]=u"C:\\Steam\\STEAMWEBHELPER.EXE";
 const char16_t ordinary[]=u"C:\\Steam\\steam.exe";
 assert(IsCEFImage(reinterpret_cast<const uint16_t*>(cef),sizeof(cef)-2));
 assert(!IsCEFImage(reinterpret_cast<const uint16_t*>(ordinary),sizeof(ordinary)-2));
 assert(!IsCEFImage(reinterpret_cast<const uint16_t*>(cef),sizeof(cef)-1));
 assert(!IsCEFImage(nullptr,0));
 Initialize(pointer,1,true);assert(Bridge==b&&Instance&&b->attached==1&&CEF);
 assert(NextId()!=NextId());
 const uint8_t code[]={0x90};
 { Capture r(1,0x10000,0,0,false);assert(r.Active());r.Stage(SR_DECODE_IR);
   std::vector<bool> bits;
   {VectorScope obs(&r,SR_CAP_RA_SEEN,bits);bits.resize(9);}
   std::vector<unsigned> v;
   {VectorScope obs(&r,SR_CAP_DFE_SEEN,v);v.resize(16);}
   try {VectorScope obs(&r,SR_CAP_DFE_SEEN,v);v.clear();throw 1;}catch(int){}
   r.Work(SR_SCAN_DFE_POP,2);r.Work(SR_SCAN_DFE_POP,3);
   r.Work(SR_SCAN_DFE_QUEUE_HIGH,8,true);r.Work(SR_SCAN_DFE_QUEUE_HIGH,3,true);
   uint64_t detail_sequence=0;for(unsigned i=0;i<129;i++)assert(r.DetailBegin(SR_PASS_DFE,detail_sequence)==(i%64==0));
   {AuxScope operation(&r,SR_AUX_DFE_INIT);}
   r.IRStage(SR_IR_SETUP);r.IRStage(SR_IR_DECODE);r.Decoded(1,1);
   r.IRStage(SR_IR_BUILD);r.Block(0x10000);r.Instruction(0x10000,code,1);
   r.IRStage(SR_IR_FINALIZE);r.Emitted(1,8,false);r.IRStage(SR_IR_PASSES);
   {PassScope p(&r,SR_PASS_X87,8);p.Complete(9);}
   {PassScope p(&r,SR_PASS_DFE,9);} // entered pass without normal return
   {PassScope p(&r,SR_PASS_RA,9);uint64_t sequence=0;
    for(unsigned i=0;i<129;i++) {
      RAScope ra(&r,sequence);assert(ra.Active()==(i%SR_RA_STRIDE==0));
      ra.Slots(9);ra.Block();ra.Stage(SR_RA_CHECK);ra.SuspectBlock();
      ra.Stage(SR_RA_REVERSE);ra.ReverseNode();ra.ReverseNode();
      ra.Stage(SR_RA_FORWARD);ra.ForwardNode();
      ra.SpillRequest(true);ra.Spill();ra.SpillRequest(false);
      ra.FillRequest();ra.Fill();ra.FillRequest();ra.Remat();
      {RANextUseScope scan(ra);ra.NextUseNode();ra.NextUseNode();scan.Complete();}
      ra.Block();ra.SpillRequest(true);
      try {RANextUseScope scan(ra);ra.NextUseNode();throw 1;} catch(int) {} // partial scan survives unwind
      ra.MergeAttempt();ra.MergeSuccess();ra.MergeAttempt();
      ra.Stage(SR_RA_CLEANUP);
      if(i!=128)ra.Complete(); // final sampled invocation exits without return
    }
    assert(sequence==129);p.Complete(9);
   }
   r.IRStage(SR_IR_OTHER);r.IRReturned(9);r.Stage(SR_OTHER);r.Finish(10,SR_GENERATED);
 }
 assert(b->frontend.capacity[SR_CAP_RA_SEEN].used_max==2);
 assert(b->frontend.capacity[SR_CAP_RA_SEEN].growth_bytes==b->frontend.capacity[SR_CAP_RA_SEEN].max);
 assert(b->frontend.capacity[SR_CAP_DFE_SEEN].observations==2&&b->frontend.capacity[SR_CAP_DFE_SEEN].growths==1);
 assert(b->frontend.capacity[SR_CAP_DFE_SEEN].growth_bytes>=16*sizeof(unsigned)&&b->frontend.capacity[SR_CAP_DFE_SEEN].used_max==16);
 assert(b->frontend.scans[SR_SCAN_DFE_POP].count==1&&b->frontend.scans[SR_SCAN_DFE_POP].total==5);
 assert(b->frontend.scans[SR_SCAN_DFE_QUEUE_HIGH].max==8&&b->frontend.detail_samples[SR_PASS_DFE]==3);
 assert(b->frontend.aux[SR_AUX_DFE_INIT].count==1);
 assert(b->frontend.calls==1&&b->frontend.returned==1&&b->frontend.decoded_instructions.total==1);
 assert(b->frontend.passes[SR_PASS_X87].count==1&&b->frontend.pass_ssa_out[SR_PASS_X87].count==1);
 assert(b->frontend.passes[SR_PASS_DFE].count==1&&!b->frontend.pass_ssa_out[SR_PASS_DFE].count);
 assert(b->frontend.ra.eligible==129&&b->frontend.ra.sampled==3&&b->frontend.ra.returned==2);
 uint64_t ra_sum=0;for(unsigned i=0;i<SR_RA_PHASES;i++)ra_sum+=b->frontend.ra.phases[i].ticks;
 assert(ra_sum==b->frontend.ra.total.ticks&&ra_sum<=b->frontend.passes[SR_PASS_RA].ticks);
 assert(b->frontend.ra.reverse_nodes.total==6&&b->frontend.ra.forward_nodes.total==3);
 assert(b->frontend.ra.slots.total==27&&b->frontend.ra.suspect_blocks.total==3);
 assert(b->frontend.ra.blocks.total==6&&b->frontend.ra.spilled_blocks.total==6);
 assert(b->frontend.ra.spilled_blocks.count==3&&b->frontend.ra.spilled_blocks.max==2);
 assert(b->frontend.ra.spill_requests.total==9&&b->frontend.ra.spills.total==3);
 assert(b->frontend.ra.fill_requests.total==6&&b->frontend.ra.fills.total==3&&b->frontend.ra.remats.total==3);
 assert(b->frontend.ra.next_use_nodes.total==9&&b->frontend.ra.next_uses.count==6&&b->frontend.ra.next_use_returned==3);
 assert(b->frontend.ra.next_uses.ticks<=b->frontend.ra.phases[SR_RA_FORWARD].ticks);
 assert(b->frontend.ra.merge_attempts.total==6&&b->frontend.ra.merge_successes.total==3);
 uint64_t ir_sum=0;for(unsigned i=0;i<SR_IR_PHASES;i++)ir_sum+=b->frontend.phases[i].ticks;
 assert(ir_sum==b->stages[SR_DECODE_IR].ticks);
 assert(b->frontend.passes[SR_PASS_X87].ticks+b->frontend.passes[SR_PASS_DFE].ticks<=b->frontend.phases[SR_IR_PASSES].ticks);
 { Capture r(1,0x10000,0,0,false);r.Block(0x10000);r.Instruction(0x10000,code,1);r.Finish(11,SR_GENERATED); }
 assert(b->kind[SR_FIRST].count==1&&b->kind[SR_NEW_GENERATION].count==1);
 uint64_t phase_sum=0;for(unsigned i=0;i<SR_STAGES;i++)phase_sum+=b->stages[i].ticks;
 assert(phase_sum==b->total.ticks&&b->total.count==2&&b->instances[SR_ORDINARY_INSTANCES].cef);
 uint64_t requested=0;
 {CapacityScope outer(&requested,5000);assert(requested==5000);
  {CapacityScope inner(&requested,6000);assert(requested==6000);}
  assert(requested==5000);
  BufferAllocated(1,10,0x100000000,4096,8192,11,0x200000000,16384,requested);
 }
 assert(!requested&&b->buffer_count==1&&b->buffers[0].reason==SR_BUFFER_CAPACITY);
 assert(b->buffers[0].instance==Instance&&b->buffers[0].old_used==4096&&b->buffers[0].requested==5000);
 {Capture r(1,0x10000,0,0,false);r.Finish(0,SR_RACED);}
 {Capture r(1,0x10000,0,0,false);r.Stage(SR_DECODE_IR);r.IRStage(SR_IR_DECODE);}
 ir_sum=0;for(unsigned i=0;i<SR_IR_PHASES;i++)ir_sum+=b->frontend.phases[i].ticks;
 assert(ir_sum==b->stages[SR_DECODE_IR].ticks&&b->frontend.calls==2&&b->frontend.returned==1);
 {Capture r(1,0x10000,0,0,true);assert(!r.Active());r.Finish(99,SR_GENERATED);}
 assert(b->outcome[SR_RACED]==1&&b->outcome[SR_FAILED]==1&&b->outcome[SR_DELIVERY]==1);
 {Capture r(1,0x10000,0,0,false);r.Unsupported();r.Finish(11,SR_GENERATED);}
 assert(b->missing_fingerprint==1);
 const auto before=b->attempts;
 {Capture r(1,0x10000,0,0,false);b->active_epoch=0;r.Finish(11,SR_GENERATED);}
 assert(b->attempts==before);
 {Capture r(1,0x10000,0,0,false);assert(!r.Active());}
 assert(b->attempts==before);
 {Capture r(1,0x10000,0,0,false);r.Stage(SR_DECODE_IR);r.IRStage(SR_IR_DECODE);
  PassScope p(&r,SR_PASS_RA,7);p.Complete(9);r.Decoded(5,1);r.IRReturned(9);
   uint64_t seq=0;RAScope ra(&r,seq);ra.Stage(SR_RA_CHECK);ra.ReverseNode();
   ra.SpillRequest(true);ra.Spill();ra.FillRequest();ra.Fill();ra.Remat();ra.MergeAttempt();ra.MergeSuccess();
   {RANextUseScope scan(ra);ra.NextUseNode();scan.Complete();}
   ra.Complete();assert(!seq&&!ra.Active());}
 assert(b->attempts==before&&b->frontend.calls==2&&b->frontend.ra.next_uses.count==6&&b->frontend.ra.spills.total==3);
 free(b);puts("PASS actual PE producer: default off, independent shared bridge, decoder fingerprint, output generation, RAII failure, races, delivery and stop");
}
'''

native=r'''
#include <pthread.h>
#include <assert.h>
#include <errno.h>
static int failed_create(pthread_t* thread,const pthread_attr_t* attr,void*(*fn)(void*),void* p){(void)thread;(void)attr;(void)fn;(void)p;return EAGAIN;}
#define pthread_create failed_create
#include "steam_compile_log.c"
#undef pthread_create
/* Exercise the real report path on a native worker-sized stack, not main's
 * larger stack. Keep the independent snapshot used for assertions on the heap. */
static void *report_on_small_stack(void *opaque){
 const uint64_t epoch=*(const uint64_t *)opaque;
 cr_report(epoch,cr_started,cr_begun_start,cr_dropped_start,"fixture-complete");
 struct cr_report *r=malloc(sizeof(*r));assert(r);
 assert(cr_snapshot(cr_bridge,epoch,r)&&r->kind[SR_FIRST].count==1);
 assert(sr_lock(cr_bridge));assert(!cr_snapshot(cr_bridge,epoch,r));sr_unlock(cr_bridge);
 free(r);return NULL;
}
int main(void){
 assert(!cr_bridge);ios_steam_compile_log_configure(1);assert(!cr_bridge); // foreground gate
 ios_steam_compile_log_set_active(1);ios_steam_compile_log_configure(0);assert(!cr_bridge);
 ios_steam_compile_log_configure(1);assert(cr_bridge&&!cr_bridge->active_epoch&&!cr_worker_started);
 cr_worker_started=1;ios_steam_compile_log_configure(1);assert(cr_bridge->active_epoch);
 uint64_t epoch=cr_bridge->active_epoch;
 struct sr_fingerprint f=sr_fingerprint_init();uint8_t code[]={0x90};
 sr_fingerprint_block(&f,0x10000);sr_fingerprint_inst(&f,0x10000,code,1);
 struct sr_ticket ticket=sr_begin(cr_bridge,1,0xe8,0x23c,1);
 ticket.cef=1;
 struct sr_timing time={0};time.ticks[SR_DECODE_IR]=24000;
 struct sr_frontend ir={0};ir.calls=ir.returned=1;
 sr_add(&ir.phases[SR_IR_BUILD],12000);sr_add(&ir.phases[SR_IR_PASSES],12000);
 sr_add(&ir.passes[SR_PASS_X87],6000);sr_work_add(&ir.pass_ssa_in[SR_PASS_X87],8);sr_work_add(&ir.pass_ssa_out[SR_PASS_X87],9);
 sr_storage_add(&ir.capacity[SR_CAP_DFE_SEEN],0,16,4,12);
 sr_storage_add(&ir.capacity[SR_CAP_DFE_SEEN],16,16,4,8);
 sr_work_add(&ir.scans[SR_SCAN_DFE_POP],12);sr_add(&ir.aux[SR_AUX_DFE_INIT],3);
 ir.detail_samples[SR_PASS_DFE]=1;
 ir.ra.eligible=65;ir.ra.sampled=ir.ra.returned=1;
 sr_add(&ir.ra.total,3000);sr_add(&ir.ra.phases[SR_RA_CHECK],1000);sr_add(&ir.ra.phases[SR_RA_FORWARD],2000);
 sr_work_add(&ir.ra.slots,9);sr_work_add(&ir.ra.reverse_nodes,7);sr_work_add(&ir.ra.forward_nodes,6);
 sr_work_add(&ir.ra.spilled_blocks,2);sr_work_add(&ir.ra.spill_requests,3);sr_work_add(&ir.ra.spills,1);
 sr_work_add(&ir.ra.fill_requests,2);sr_work_add(&ir.ra.fills,1);sr_work_add(&ir.ra.remats,1);
 sr_work_add(&ir.ra.next_use_nodes,9);sr_work_add(&ir.ra.merge_attempts,6);sr_work_add(&ir.ra.merge_successes,2);
 sr_add(&ir.ra.next_uses,240);sr_add(&ir.ra.next_uses,480);ir.ra.next_use_returned=1;
 assert(sr_finish_full(cr_bridge,ticket,(struct sr_key){.owner=5,.rip=0x10000},f,10,SR_GENERATED,24000,&time,(struct sr_output){0},&ir));
 sr_buffer_record(cr_bridge,(struct sr_buffer_event){.epoch=epoch,.instance=1,.owner=5,.generation=10,
     .reason=SR_BUFFER_INITIAL,.ticks=cr_bridge->started_ticks});
 assert(cr_bridge->buffer_count==1);
 // Force the CEF thread below top eight; frontend data must still be printed.
 for(unsigned i=0;i<8;i++)for(unsigned j=0;j<2;j++)
   assert(sr_finish(cr_bridge,sr_begin(cr_bridge,2,0xa8,0x100+i,1),(struct sr_key){.owner=6,.rip=0x20000+i*16},f,11,SR_RACED,1));
 pthread_attr_t attr;pthread_t reporter;
 assert(!pthread_attr_init(&attr));
 assert(!pthread_attr_setstacksize(&attr,512*1024));
 assert(!pthread_create(&reporter,&attr,report_on_small_stack,&epoch));
 assert(!pthread_attr_destroy(&attr));
 assert(!pthread_join(reporter,NULL));
 assert(!cr_stop_reason(1,1,0));assert(!strcmp(cr_stop_reason(1,1+CR_DURATION_NS,0),"duration-complete"));
 assert(!strcmp(cr_stop_reason(1,1,SR_MAX_COMPLETIONS),"event-budget"));
 assert(!strcmp(cr_stop_reason(2,1,0),"clock-error"));
 ios_steam_compile_log_configure(0);assert(!cr_bridge->active_epoch);
 ios_steam_compile_log_configure(1);assert(cr_bridge->active_epoch!=epoch&&!cr_bridge->attempts&&!cr_bridge->frontend.calls);
 assert(!sr_finish(cr_bridge,ticket,(struct sr_key){.owner=5,.rip=0x10000},f,99,SR_GENERATED,24000));
 ios_steam_compile_log_set_active(0);assert(!cr_bridge->active_epoch);
 ios_steam_compile_log_set_active(1);assert(!cr_bridge->active_epoch);
 puts("PASS native compile logger: independent default off, foreground/manual/session stop, no automatic resume, bounded duration/event budget, report and old-scope isolation");
}
'''

with tempfile.TemporaryDirectory(prefix='mdeck-reasons-') as tmp:
    work=Path(tmp)
    deps=work/'include/FEXCore/Utils';deps.mkdir(parents=True)
    for name in ['SteamCompileReason.h','steam_compile_reason_abi.h']:
        shutil.copyfile(patches/name,deps/name)
    for name,source,cpp in [('classify',core,False),('producer',producer,True),('native',native,False)]:
        src=work/(name+('.cpp' if cpp else '.c'));src.write_text(source)
        modes=['wow64','arm64ec'] if cpp else (['host-O0','host'] if name=='native' else ['host'])
        for mode in modes:
            out=work/(name+'-'+mode)
            flags=['xcrun','clang++' if cpp else 'clang','-std=c++20' if cpp else '-std=c11',
                   '-O0' if mode=='host-O0' else '-O1','-g','-Wall','-Wextra','-Werror','-Wno-unused-function','-fsanitize=address,undefined',
                   '-fno-sanitize-recover=all','-pthread','-I'+str(deps),'-I'+str(root/'build/ntdll-unix')]
            if mode=='arm64ec':flags.append('-DARCHITECTURE_arm64ec')
            subprocess.run(flags+[str(src),'-o',str(out)],check=True)
            result=subprocess.run([str(out)],text=True,capture_output=True,timeout=45)
            if result.returncode:print(result.stdout,result.stderr);result.check_returncode()
            print(result.stdout,end='')
            if name=='native':
                assert 'reason=fixture-complete' in result.stderr
                assert 'kind=first-observed count=1 total_wall_ms=1.000000' in result.stderr
                assert 'first_observed=1' in result.stderr and 'reason=worker-create-failed' in result.stderr
                for prefix in ['steam-compile-instance','steam-compile-unknown','steam-compile-time','steam-compile-generation','steam-compile-buffer','steam-compile-ir','steam-compile-ir-work','steam-compile-ir-pass','steam-compile-ra','steam-compile-ra-work','steam-compile-ra-detail','steam-compile-ra-next-use','steam-compile-storage','steam-compile-work','steam-compile-operation']:
                    assert '['+prefix+']' in result.stderr
                assert 'parent_ticks=24000 accounted_ticks=24000' in result.stderr
                assert 'parent_ticks=3000 accounted_ticks=3000' in result.stderr
                assert 'eligible=65 samples=1 returned=1 stride=64' in result.stderr
                assert 'spilled_blocks=2/2/1 spill_requests=3/3/1 spills=1/1/1' in result.stderr
                assert 'fill_requests=2/2/1 fills=1/1/1 remats=1/1/1' in result.stderr
                assert 'next_use_nodes=9/9/1 merge_attempts=6/6/1 merge_successes=2/2/1' in result.stderr
                assert 'calls=2 returned=1 total_wall_ms=0.030000 mean_wall_ms=0.015000 max_wall_ms=0.020000' in result.stderr
                assert re.search(r'\[steam-compile-ra-detail\].*scope=thread instance=1 tid=023c samples=1',result.stderr)
                assert re.search(r'\[steam-compile-ir\].*scope=thread instance=1 tid=023c calls=1',result.stderr)
                assert re.search(r'\[steam-compile-ir-pass\].*pass=x87-stack calls=1',result.stderr)
    # Generate real iPhoneOS objects as well: syntax-only and host execution do
    # not catch platform-specific lowering of aggregate temporaries/inlining.
    # A 32 KiB per-function frame ceiling leaves room on the 512 KiB worker stack.
    sdk=subprocess.check_output(['xcrun','--sdk','iphoneos','--show-sdk-path'],text=True).strip()
    for optimization in ['-O0','-O1','-O2','-Os']:
        subprocess.run(['xcrun','--sdk','iphoneos','clang','-target','arm64-apple-ios17.0','-isysroot',sdk,
                        '-std=c11','-Wall','-Wextra','-Werror','-Wframe-larger-than=32768',optimization,
                        '-c',str(root/'build/ntdll-unix/steam_compile_log.c'),
                        '-o',str(work/f'logger-frame{optimization}.o')],check=True)
    print('PASS compile logger: 512 KiB pthread at O0/O1; iPhoneOS stack frames <=32 KiB at O0/O1/O2/Os')
    # Full patch chain on copies of the actual pin, preserving local FEX.
    source=work/'patched';source.mkdir();subprocess.run(['git','init','-q',str(source)],check=True)
    names=set()
    for p in patches.glob('*.patch'):names.update(re.findall(r'^--- a/(.+)$',p.read_text(),re.M))
    for name in names:
        out=source/name;out.parent.mkdir(parents=True,exist_ok=True)
        out.write_bytes(subprocess.check_output(['git','-C',str(root/'FEX'),'show','HEAD:'+name]))
    for p in sorted(patches.glob('*.patch')):
        subprocess.run(['git','-C',str(source),'apply','--check',str(p)],check=True)
        subprocess.run(['git','-C',str(source),'apply',str(p)],check=True)
        subprocess.run(['git','-C',str(source),'apply','--reverse','--check',str(p)],check=True)
    core_text=(source/'FEXCore/Source/Interface/Core/Core.cpp').read_text()
    assert 'Reason->Instruction(InstAddress, DecodedInfo->InstBytes, DecodedInfo->InstSize)' in core_text
    assert 'Reason->Block(Block.Entry)' in core_text and 'Reason && HasCustomIR' in core_text
    assert core_text.index('Reason.Finish(0, SR_RACED)')<core_text.index('auto DebugData = fextl::make_unique<FEXCore::Core::DebugData>();',core_text.index('ContextImpl::CompileCodeResult ContextImpl::CompileCode'))
    assert 'Reason.Finish(MDECK_REASON_GENERATION(CompiledCode),' in core_text
    assert 'Reason->IRStage(SR_IR_DECODE)' in core_text and 'Reason->IRStage(SR_IR_FINALIZE)' in core_text
    assert 'Thread->PassManager->Run(IREmitter, Reason)' in core_text
    manager=(source/'FEXCore/Source/Interface/IR/PassManager.cpp').read_text()
    for stage in ['SR_PASS_X87','SR_PASS_DFE','SR_PASS_RA','SR_PASS_DUMP']:assert stage in manager
    assert manager.count('FEXCore::CompileReason::PassScope Timing')==2
    assert manager.count('Pass->RunWithReason(IREmit, Reason)')==2
    assert manager.count('Timing.Complete(Reason ? IREmit->ViewIR().GetSSACount() : 0)')==2
    backend=(source/'FEXCore/Source/Interface/Core/CPUBackend.cpp').read_text()
    pos=backend.index('auto Buffer = fextl::make_shared<CodeBuffer>(Size);')
    assert backend.index('Buffer->MDeckReasonGeneration =',pos)<backend.index('Latest = Buffer;',pos)
    jit=(source/'FEXCore/Source/Interface/Core/JIT/JIT.cpp').read_text()
    pos=jit.index('if (GetCursorOffset() > OutputCapacity || TempSize > OutputCapacity - GetCursorOffset())')
    assert jit.index('CodeData.MDeckReasonGeneration = CurrentCodeBuffer->ActiveCodeGeneration();',pos)>jit.index('CTX->ClearCodeCache(ThreadState, true, Reason);',pos)
    assert 'Reason->Stage(SR_BUFFER_WAIT)' in jit and 'Reason->Stage(SR_LOOKUP_WAIT)' in jit
    assert 'Reason->Stage(SR_OUTPUT)' in jit and 'Reason.Stage(SR_DECODE_IR)' in core_text
    assert 'MDECK_REASON_CAPACITY(ReasonCapacity, CodeBuffers, TempSize)' in jit
    assert jit.index('CodeData.MDeckReasonOutput =',pos)>jit.index('memcpy(WritePtr(',pos)
    assert 'CompileReason::BufferAllocated(MDeckReasonOwner,' in backend
    for path in ['WOW64','ARM64EC']:
        text=(source/f'Source/Windows/{path}/Module.cpp').read_text()
        assert 'CompileReason::Initialize(ReasonBridge,' in text
        assert text.index('CompileReason::Initialize(ReasonBridge,')<text.index('CTX->InitCore();')
        assert 'CompileReason::IsCEFImage' in text
        assert '#include <FEXCore/Utils/DFEScratch.h>' in text
        assert text.index('MDeckDFE::Configure(getenv("MADEIRA_FEX_DFE_REUSE"))')<text.index('CTX->InitCore();')
        assert text.index('MDeckDFE::Configure(')<text.index('if (const char* ReasonBridge'), 'DFE choice must not depend on logging'
        assert '[fex-dfe] path=' in text

        assert '#include <FEXCore/Utils/SteamCompileReason.h>' in text, 'PE initializer needs its direct declaration'
    ra_text=(source/'FEXCore/Source/Interface/IR/Passes/RegisterAllocationPass.cpp').read_text()
    # Actual call-site coverage: all assignment and fill paths carry the stack scope.
    assert ra_text.count('AssignReg(')==4 and ra_text.count('SpillReg(')==2
    assert ra_text.count('InsertFill(')==2 and ra_text.count('CalculateNextUses(')==2
    for args in ['Copy, IROp, Timing);','Fill, IROp, Timing);','CodeNode, IROp, Timing);',
                 'SpillReg(Class, Block, Pivot, Timing);','InsertFill(Old, Timing);','CalculateNextUses(Block, Exclude, Timing);']:
        assert args in ra_text
    scan=ra_text[ra_text.index('  void CalculateNextUses('):ra_text.index('  void SpillReg(')]
    assert scan.index('RANextUseScope ScanTiming(Timing)')<scan.index('SourcesNextUses.clear()')
    assert scan.index('Timing.NextUseNode()')<scan.index('if (IROp == Until)')
    assert scan.index('ScanTiming.Complete()')>scan.index('SourceIndex = SourcesNextUses.size()')
    spill=ra_text[ra_text.index('  void SpillReg('):ra_text.index('  void RemapReg(')]
    assert spill.index('Timing.SpillRequest(!AnySpilled)')<spill.index('if (!AnySpilled)')
    assert spill.index('Timing.Spill()')>spill.index('IREmit->_SpillRegister(')
    fill=ra_text[ra_text.index('  Ref InsertFill('):ra_text.index('  // IP of next-use')]
    assert fill.index('Timing.Remat()')>fill.index('IREmit->_Constant(')
    assert fill.index('Timing.Fill()')>fill.index('IREmit->_FillRegister(')
    assert 'LastNode && TryPostRAMergeWithReason(LastNode, CodeNode, IROp, Timing)' in ra_text
    assert 'const bool Merged = TryPostRAMerge(LastNode, CodeNode, IROp, Timing);' in ra_text
    assert 'if (Merged) Timing.MergeSuccess();' in ra_text
    # Native builds must not gain PE symbol dependencies from the header.
    noop=work/'noop.cpp';noop.write_text('#include "SteamCompileReason.h"\nint main(){MDECK_COMPILE_CAPTURE(r,unused,0,0,0,false);r.IRStage(SR_IR_BUILD);r.Decoded(1,1);r.Emitted(1,8,false);r.IRReturned(8);FEXCore::CompileReason::PassScope p(&r,SR_PASS_X87,8);p.Complete(8);uint64_t seq=0;FEXCore::CompileReason::RAScope ra(&r,seq);ra.Stage(SR_RA_FORWARD);ra.ForwardNode();ra.SpillRequest(true);ra.Spill();ra.FillRequest();ra.Fill();ra.Remat();ra.MergeAttempt();ra.MergeSuccess();{FEXCore::CompileReason::RANextUseScope scan(ra);ra.NextUseNode();scan.Complete();}ra.Complete();r.Finish(0,SR_FAILED);}\n')
    subprocess.run(['xcrun','clang++','-std=c++20','-Wall','-Wextra','-Werror','-I'+str(deps),str(noop),'-o',str(work/'noop')],check=True)
    subprocess.run([str(work/'noop')],check=True)

bridge=(root/'app/Madeira/WineProcessBridge.m').read_text()
assert bridge.index('unsetenv("MADEIRA_STEAM_COMPILE_REASONS")')<bridge.index('export_config_variable(k, v)')
assert bridge.index('getenv("MADEIRA_STEAM_COMPILE_REASONS")')>bridge.index('dup2(logfd, STDERR_FILENO) >= 0')
assert bridge.count('ios_steam_compile_log_configure(0);')==2
ui=(root/'app/Madeira/Library.swift').read_text()
toggle = ui[ui.index('Toggle("Compilation reason logging"'):ui.index('.accessibilityIdentifier("steam-compile-reason-logging")')]
update = toggle.index('let text = SteamCompileReasonSettings.text(previous, enabled: enabled)')
assert toggle.index('let previous = file.text') < update < toggle.index('guard file.write(text, replacing: previous)')
assert 'Button("Stop compilation reason logging") { winios_compile_reason_stop() }' in ui
print('PASS full patch-chain, decoder byte provenance, buffer identity before publication, independent UI/env/lifecycle, iPhoneOS syntax and native no-op')
print('UNRUN: complete FEX PE compile/link, device classifications, coverage and diagnostic overhead')
