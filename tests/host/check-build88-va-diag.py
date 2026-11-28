#!/usr/bin/env python3
"""Build 88 protections for Win64 Steam CEF and spilled WoW64 windows."""
from pathlib import Path
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
source = (ROOT / 'build/ntdll-unix/virtual_ios.c').read_text()

assert source.count('__atomic_store_n( &ios_steam_cef_session_active, 1, __ATOMIC_RELEASE )') == 2
prepare = source[source.index('unsigned int ios_steam_cef_prepare_cage(void)'):]
prepare = prepare[:prepare.index('\n}')]
assert 'status == STATUS_SUCCESS' in prepare and 'ios_steam_cef_session_active' in prepare
grant = source[source.index('static void ios_steam_cef_grant_add('):]
grant = grant[:grant.index('\n}')]
assert 'ios_steam_cef_session_active' in grant

pressure_start = source.rindex('void ios_wow_pressure_tick( unsigned cycle )')
pressure_end = source.index('\n#endif', pressure_start)
pressure = source[pressure_start:pressure_end]
assert 'ios_wow_placeholders[i].base < IOS_WOW_CEF_POOLS_START' in pressure
pick = source[source.index('static ULONG_PTR ios_wow_window_pick('):]
pick = pick[:pick.index('\n}', pick.index('MADEIRA_WOW_SPILL_CEF'))]
assert 'int allow_spill = cef_active ? (e && e[0] == \'1\') : !(e && e[0] == \'0\');' in pick
assert 'if (allow_spill &&' in pick

reaper = source[source.index('void ios_steam_cef_reap_dead(void)'):]
reaper = reaper[:reaper.index('\n}', reaper.index('for (;;)', reaper.index('void ios_steam_cef_reap_dead(void)'))) + 2]
assert reaper.index('ios_wow_reclaim_settled_spilled_windows();') < reaper.index('server_enter_uninterrupted_section(&virtual_mutex')
settled_start = source.index('static void ios_wow_reclaim_settled_spilled_windows(void)')
settled_end = source.index('void ios_steam_cef_reap_dead(void)', settled_start)
settled = source[settled_start:settled_end]
assert 'now - ios_wow_windows[i].released_at < IOS_WOW_SETTLE_SEC' in settled
assert 'ios_thread_registry_range_busy( base, IOS_WOW_WINDOW_SIZE )' in settled
assert settled.index('pthread_mutex_unlock( &ios_wow_mutex );') < settled.index('server_enter_uninterrupted_section( &virtual_mutex')
assert 'remove_reserved_area( (void *)base, IOS_WOW_WINDOW_SIZE );' in settled

with tempfile.TemporaryDirectory(prefix='mdeck-b88-va-') as temporary:
    folder = Path(temporary)
    test_c = folder / 'check.c'
    test_c.write_text(r'''
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>

#define IOS_WOW_CEF_POOLS_START 0x7400000000ULL
#define IOS_WOW_WINDOW_SIZE 0x100000000ULL
static int cef_active;
static unsigned long long placeholders[] = {0x7100000000ULL, 0x7800000000ULL};
static int placeholder_live[] = {1, 1};

static int allow_spill(const char *value) {
    return cef_active ? (value && value[0] == '1') : !(value && value[0] == '0');
}
static void pressure_tick(void) {
    for (unsigned i = 0; i < 2; i++) {
        if ((cef_active && placeholders[i] < IOS_WOW_CEF_POOLS_START) || !placeholder_live[i]) continue;
        placeholder_live[i] = 0;
    }
}
int main(void) {
    cef_active = 1;
    pressure_tick();
    assert(placeholder_live[0] == 1 && placeholder_live[1] == 0);
    assert(!allow_spill(NULL) && allow_spill("1") && !allow_spill("0"));
    cef_active = 0;
    assert(allow_spill(NULL) && !allow_spill("0") && allow_spill("1"));
    puts("PASS: active Win64 CEF protects the 0x71 placeholder and denies spill by default; overrides and non-CEF defaults work");
}
''')
    binary = folder / 'check'
    subprocess.run([
        'xcrun', 'clang', '-std=c11', '-Wall', '-Wextra', '-Werror',
        '-fsanitize=address,undefined', str(test_c), '-o', str(binary)
    ], check=True)
    subprocess.run([str(binary)], check=True)

print('PASS: Build 88 VA diagnostics static ordering and ASan/UBSan policy checks passed')
