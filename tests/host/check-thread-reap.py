#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 125hz
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""ml2290, from a tester's log of 2026-10-31: a launcher installer ran its 32-bit VC++
redistributables one after the other. The second got the first's WoW window and TEB
addresses, and exit_thread's raw prev_teb hand-off named the thread that was exiting:
its worker thread freed its own kernel stack (unregister_view+4, the stack fault waiting
for the virtual_mutex it held) and the installer waited on that thread forever.

- build/ntdll-unix/thread_ios.c: exit_thread takes the checked hand-off
  (ios_ea_reap_exited_thread, virtual_ios.c) by default; env.MADEIRA_THREAD_REAP_CHECKED=0
  restores the upstream hand-off unless MADEIRA_EA_CEF=1.

Run the production hand-off with controlled join outcomes and list mutations.
"""
import os, subprocess, sys, tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
failures = 0


def check(cond, text):
    global failures
    print(('PASS: ' if cond else 'FAIL: ') + text)
    if not cond:
        failures += 1


def body(src, name, stop='\n}\n'):
    i = src.index(name)
    return src[i:src.index(stop, i)]


thread = (ROOT / 'build/ntdll-unix/thread_ios.c').read_text(encoding='utf-8', errors='replace')
exit_thread = body(thread, 'static DECLSPEC_NORETURN void exit_thread( int status )')
check('getenv( "MADEIRA_THREAD_REAP_CHECKED" )' in exit_thread, 'exit_thread reads env.MADEIRA_THREAD_REAP_CHECKED')
check("if (!(checked && checked[0] == '0') || (ea_cef && !strcmp( ea_cef, \"1\" )))" in exit_thread,
      'the checked hand-off is the default; 0 restores the old one unless MADEIRA_EA_CEF=1')
gate = exit_thread[exit_thread.index('const char *checked'):]
check(gate.index('ios_ea_reap_exited_thread( get_thread_data() );') < gate.index('InterlockedExchangePointer( &prev_data'),
      'the checked hand-off is the first branch, prev_data the fallback')

virtual = (ROOT / 'build/ntdll-unix/virtual_ios.c').read_text(encoding='utf-8', errors='replace')
reap = body(virtual, 'void ios_ea_reap_exited_thread( struct thread_data *current )')
check('retired.data != current' in reap and '!pthread_equal( retired.pthread_id, pthread_self() )' in reap,
      'the reaper never joins or frees the calling thread')
check('ios_ea_retired_thread_matches( &retired )' in reap and 'virtual_free_thread_data( retired.data );' in reap,
      'the previous thread is found in the live TEB list again before its stacks are freed')

source = virtual[virtual.index('struct ios_ea_retired_thread\n{'):virtual.index('/* LDT support */', virtual.index('struct ios_ea_retired_thread\n{'))]
harness = r'''
#include <stdint.h>
#include <signal.h>
#include <stdio.h>
#include <assert.h>
#include <pthread.h>
typedef uintptr_t ULONG_PTR;
typedef struct { unsigned UniqueProcess, UniqueThread; } CLIENT_ID;
typedef struct { CLIENT_ID ClientId; } TEB;
struct thread_data { TEB *teb; pthread_t pthread_id; struct thread_data *next; };
static TEB first, second;
static struct thread_data a, b, *teb_list;
static int virtual_mutex, joins, freed, scenario;
static pthread_t caller;
#define LIST_FOR_EACH_ENTRY(it,list,type,member) for (it=teb_list; it; it=it->next)
#define server_enter_uninterrupted_section(m,s) do { (void)(s); assert(!*(m)); *(m)=1; } while(0)
#define server_leave_uninterrupted_section(m,s) do { assert(*(m)); *(m)=0; } while(0)
#define pthread_self() caller
#define pthread_equal(x,y) ((x)==(y))
static int join_thread(pthread_t id) {
    assert(!virtual_mutex && id==a.pthread_id && id!=caller);
    ++joins;
    if (scenario==2) first.ClientId.UniqueProcess++;
    if (scenario==3) teb_list=&b;
    if (scenario==4) a.teb=&second;
    return scenario==1;
}
#define pthread_join(id,ret) join_thread(id)
static void virtual_free_thread_data(struct thread_data *data) {
    assert(virtual_mutex && data==&a && joins==1);
    ++freed;
}
''' + source + r'''
int main(void) {
    for (scenario=0;scenario<10;scenario++) {
        ios_ea_pending_thread=(struct ios_ea_retired_thread){0};
        joins=freed=0;
        first=(TEB){{1,10}}; second=(TEB){{1,11}};
        a=(struct thread_data){&first,(pthread_t)1,&b};
        b=(struct thread_data){&second,(pthread_t)2,NULL};
        teb_list=&a; caller=a.pthread_id;
        ios_ea_reap_exited_thread(&a);
        assert(!virtual_mutex && ios_ea_pending_thread.data==&a);
        if (scenario==5) first.ClientId.UniqueThread++;
        if (scenario==6) a.pthread_id=(pthread_t)3;
        if (scenario==7) teb_list=&b;
        if (scenario==8) b.pthread_id=caller;
        if (scenario!=9) caller=b.pthread_id;
        ios_ea_reap_exited_thread(&b);
        assert(!virtual_mutex && joins==(scenario<5) && freed==(scenario==0));
        assert(ios_ea_pending_thread.data==(scenario==9 ? &a : &b));
    }
    ios_ea_reap_exited_thread(&a);
    assert(!virtual_mutex && !joins && !freed);
}
'''
with tempfile.TemporaryDirectory() as folder:
    exe = Path(folder) / 'reap'
    subprocess.run([os.getenv("CC", "cc"), "-x", "c", "-std=gnu11", "-Wall", "-Werror", "-", "-o", exe],
                   input=harness, text=True, check=True)
    subprocess.run([exe], check=True)
    check(True, "release only after a successful join with unchanged identity and list membership")

catalog = ROOT / 'app/Madeira/ConfigCatalog.generated.swift'
if catalog.exists():
    check('key: "env.MADEIRA_THREAD_REAP_CHECKED"' in catalog.read_text(encoding='utf-8'),
          'the config catalog documents env.MADEIRA_THREAD_REAP_CHECKED')

print(f'check-thread-reap: {"OK" if not failures else f"{failures} FAILED"}')
sys.exit(1 if failures else 0)
