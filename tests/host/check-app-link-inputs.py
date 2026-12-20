#!/usr/bin/env python3
"""Check the source membership and native exports required by the iOS app link."""
from pathlib import Path
import collections
import plistlib
import re
import shutil
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]


def function(source, head):
    start = source.index(head)
    end = source.index('{', start) + 1
    depth = 1
    while depth:
        depth += (source[end] == '{') - (source[end] == '}')
        end += 1
    return source[start:end]


project = root / 'app/Madeira.xcodeproj/project.pbxproj'
ids = re.findall(r'^\s*([A-F0-9]+) /\*.*?\*/ = \{', project.read_text(), re.M)
duplicates = [key for key, count in collections.Counter(ids).items() if count > 1]
assert not duplicates, duplicates
objects = plistlib.loads(subprocess.check_output(['plutil', '-convert', 'xml1', '-o', '-', str(project)]))['objects']
sources = objects['A3000002']['files']
paths = [objects[objects[key]['fileRef']]['path'] for key in sources]
for name in ['PhonePointer.m', 'GestureZones.swift', 'ObeliskLinux.swift', 'ObeliskLinuxDisplay.swift',
             'LinuxRuntimeInstaller.swift', 'LinuxRuntimeStore.swift', 'SessionInput.swift',
             'SwiftWCP/wcp_untar.c', 'SwiftSteam/Content/DualNetworkDownload.swift']:
    if (root / 'app/Madeira' / name).exists():
        assert paths.count(name) == 1, (name, paths.count(name))
for name in ['SwiftWCP/wcp_untar.c', 'LinuxRuntimeStore.swift', 'ObeliskLinux.swift', 'ObeliskLinuxDisplay.swift']:
    assert paths.count(name) == 1
resources = [objects[objects[key]['fileRef']]['path'] for key in objects['A3000003']['files']]
for name in ('game-config-folders.txt', 'run-status.json', 'openal', 'nls', 'gl', 'vulkan', 'arm64ec-windows'):
    assert resources.count(name) == 1
assert not any('ObeliskCore.framework' in p or 'DXMTNative.framework' in p for p in paths + resources)
print('PASS unique project IDs, bridge and source membership, resources and optional Linux bundle separation')

virtual = (root / 'build/ntdll-unix/virtual_ios.c').read_text()
adapter_path = root / 'build/win32u-unix/vulkan_ios.c'
adapter = adapter_path.read_text() if adapter_path.exists() else ''
bridge = (root / 'app/Madeira/WineProcessBridge.m').read_text()
assert 'madeira_vulkan_symbol' not in bridge, 'optional backend must not be an app link dependency'
with tempfile.TemporaryDirectory(prefix='madeira-app-link-') as folder:
    folder = Path(folder)

    native_build = (root / 'build/ntdll-unix/build.sh').read_text()
    tls_check = native_build[native_build.index('if [ ${#GNUTLS_DEFS[@]} -gt 0 ]; then'):
                             native_build.index('# OpenGL:')]
    tls_probe = 'set -euo pipefail\nOBJ_DIR=$1\nGNUTLS_DEFS=(enabled)\n' + tls_check

    def compile_tls(module, missing=None):
        names = [f'{module}_{table}' for table in ['unix_call_funcs', 'unix_call_wow64_funcs']]
        source = '\n'.join(f'const void *{name}[] = {{0}};' for name in names if name != missing)
        if missing:
            source += f'\nextern const void *{missing}[];\nconst void *reference = {missing};\n'
        subprocess.run(['xcrun', 'clang', '-x', 'c', '-c', '-', '-o', str(folder / f'{module}_unixlib.o')],
                       input=source, text=True, check=True)

    tls_modules = ['secur32', 'crypt32']
    for module in tls_modules:
        compile_tls(module)
    result = subprocess.run(['bash', '-c', tls_probe, 'tls-probe', str(folder)], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    for module in tls_modules:
        for table in ['unix_call_funcs', 'unix_call_wow64_funcs']:
            compile_tls(module, f'{module}_{table}')
            result = subprocess.run(['bash', '-c', tls_probe, 'tls-probe', str(folder)], capture_output=True, text=True)
            assert result.returncode != 0 and f'{module} did not build its {table} table' in result.stderr, result.stderr
        compile_tls(module)
    for module in tls_modules:
        (folder / f'{module}_unixlib.o').unlink()
    result = subprocess.run(['bash', '-c', tls_probe.replace('GNUTLS_DEFS=(enabled)', 'GNUTLS_DEFS=()'),
                             'tls-probe', str(folder)], capture_output=True, text=True)
    assert result.returncode == 0, result.stderr
    print('PASS real TLS objects require all four defined backend tables (secur32, crypt32); disabled GnuTLS skips the check')

    # Compile the actual CEF owners, execute the production ar command, and
    # link their APIs. Other archive members are placeholders: this gate
    # specifically catches compiled-but-not-archived CEF translation units.
    cef = folder / 'cef-archive'
    cef.mkdir()
    archive_head = 'ar rcs "$OBJ_DIR/libntdll_unix.a"'
    archive_command = archive_head + native_build.split(archive_head, 1)[1].split('\n\n', 1)[0]
    members = re.findall(r'"\$OBJ_DIR/([^"/]+\.o)"', archive_command)
    real_modules = ['steam_cef_guard', 'steam_cef_pools', 'steam_hotspot', 'steam_compile_log',
                    'proc_qos_ios', 'memory_policy_ios']
    owners = [module + '.o' for module in real_modules] + ['virtual.o']
    for member in owners:
        assert members.count(member) == 1, (member, 'required once in production archive')
    export_check = native_build.split('# Verify CEF APIs in the archive,', 1)[1]
    export_check = export_check[export_check.index('cef_symbols='):export_check.index('# End CEF export check.')]
    # Reference every symbol in the production loop, including new APIs as they are added.
    symbols = export_check.split('for symbol in ', 1)[1].split('; do', 1)[0].replace('\\\n', ' ').split()
    assert symbols and all(re.fullmatch(r'\w+', name) for name in symbols), symbols
    archive_probe = 'set -euo pipefail\nOBJ_DIR=$1\n' + archive_command + '\n' + export_check
    export_probe = 'set -euo pipefail\nOBJ_DIR=$1\n' + export_check
    empty = cef / 'empty.o'
    subprocess.run(['xcrun', 'clang', '-x', 'c', '-c', '-', '-o', str(empty)],
                   input='void fixture_unused_archive_member(void) {}\n', text=True, check=True)
    for member in members:
        shutil.copyfile(empty, cef / member)
    # virtual_ios.c needs the full Wine runtime. Model only its exports and
    # dependencies here, while compiling all standalone owners from production.
    subprocess.run(['xcrun', 'clang', '-x', 'c', '-c', '-', '-o', str(cef / 'virtual.o')],
                   input='''#include <stdint.h>
volatile int ios_eco_gen = 1;
void *ios_jit_current_peb(void) { return 0; }
void ios_steam_cef_grants_mark_dead(void *peb) { (void)peb; }
void ios_steam_cef_reap_dead(void) {}
void ios_steam_cef_reap_dead_wait(uint64_t ms) { (void)ms; }
int ios_steam_cef_has_va_footprint(void) { return 0; }
void ios_steam_cef_reap_dead_for_game(int skip_grace) { (void)skip_grace; }
void ios_dead_reclaim_register_peb(void *peb, int initial) { (void)peb; (void)initial; }
uint32_t ios_dead_reclaim_peb_gen(void *peb) { (void)peb; return 0; }
''', text=True, check=True)
    for module in real_modules:
        subprocess.run(['xcrun', 'clang', '-O2', '-fvisibility=hidden', '-c',
                        str(root / 'build/ntdll-unix' / (module + '.c')), '-o', str(cef / (module + '.o'))], check=True)
    subprocess.run(['bash', '-c', archive_probe, 'cef-archive', str(cef)], check=True)
    link_source = cef / 'Link.c'
    link_source.write_text('''#include <stdint.h>
#include <assert.h>
#include <pthread.h>
#include "steam_cef_guard.h"
#include "steam_cef_pools.h"
#include "steam_hotspot.h"
#include "steam_compile_log.h"
#include "proc_qos_ios.h"
#include "../madeira_mem_policy.h"
void ios_dead_reclaim_register_peb(void *peb, int initial);
uint32_t ios_dead_reclaim_peb_gen(void *peb);
/* The host link has neither wineserver nor the iOS memory headroom API. */
void madeira_memory_notify_wake_server(void) {}
size_t os_proc_available_memory(void) { return 0; }
void madeira_steam_cef_address_failure(const char *run) { (void)run; }
void madeira_steam_initial_window_failure(const char *run) { (void)run; }
/* Runtime owners are deliberately placeholders in this archive fixture.
 * Supply their real dependency surface; the sampler itself is production. */
pthread_key_t ios_teb_tls_key;
void *ios_jit_rx_base_global;
size_t ios_jit_pool_size_global;
int ios_jit_low_contains(uintptr_t pc) { (void)pc; return 0; }
int ios_jit_pool_image_pc(uintptr_t pc, uintptr_t *out) { (void)pc; (void)out; return 0; }
static volatile const uintptr_t required[] = {
''' + ',\n'.join(f'    (uintptr_t){name}' for name in symbols) + '''
};
int main(void) { for (unsigned i=0;i<sizeof(required)/sizeof(required[0]);i++) assert(required[i]); return 0; }
''')
    link_command = ['xcrun', 'clang', '-I', str(root / 'build/ntdll-unix'), str(link_source),
                    str(cef / 'libntdll_unix.a'), '-o', str(cef / 'linked')]
    subprocess.run(link_command, check=True)
    subprocess.run([str(cef / 'linked')], check=True)
    for missing in owners:
        subprocess.run(['xcrun', 'ar', '-d', str(cef / 'libntdll_unix.a'), missing], check=True)
        absent = subprocess.run(['bash', '-c', export_probe, 'cef-export', str(cef)], capture_output=True, text=True)
        assert absent.returncode != 0 and 'is missing ' in absent.stderr, absent.stderr
        absent = subprocess.run(link_command, capture_output=True, text=True)
        assert absent.returncode != 0 and 'Undefined symbols' in absent.stderr, absent.stderr
        subprocess.run(['bash', '-c', archive_probe, 'cef-archive', str(cef)], check=True)
    print(f'PASS production archive links all {len(symbols)} exports and rejects each missing owner ({len(owners)} objects)')

    def run_probe(name, source, flags=()):
        path = folder / name
        path.write_text(source)
        exe = folder / 'probe'
        subprocess.run(['xcrun', 'clang', '-Wall', '-Werror', str(path), '-o', str(exe), *flags], check=True)
        subprocess.run([str(exe)], check=True)

    signal = (root / 'build/ntdll-unix/signal_arm64_ios.c').read_text()
    if 'ios_addr_max_prot' in virtual or 'ios_addr_max_prot' in signal:
        run_probe('protection.c', '''
    #include <assert.h>
    #include <stdint.h>
    #include <mach/mach.h>
    #include <mach/mach_vm.h>
    #include <sys/mman.h>
    #include <unistd.h>
    ''' + function(virtual, 'static int ios_query_host_region(') + '\n' +
            function(virtual, 'int ios_addr_max_prot(') + '''
    int main(void)
    {
        size_t page = (size_t)sysconf(_SC_PAGESIZE);
        char *map = mmap(NULL, page * 3, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
        assert(map != MAP_FAILED);
        int current = -1, maximum = ios_addr_max_prot(map, &current);
        assert(current == (VM_PROT_READ | VM_PROT_WRITE));
        assert(maximum >= 0 && (maximum & current) == current);
        assert(ios_addr_max_prot(map + page - 1, NULL) == maximum);
        assert(mprotect(map, page, PROT_READ) == 0);
        assert(ios_addr_max_prot(map, &current) == maximum && current == VM_PROT_READ);
        assert(munmap(map + page, page) == 0);
        current = 123;
        assert(ios_addr_max_prot(map + page, &current) == -1 && current == 123);
        assert(ios_addr_max_prot(map + page * 2 - 1, &current) == -1 && current == 123);
        assert(ios_addr_max_prot(map + page * 2, &current) >= 0);
        current = 456;
        assert(ios_addr_max_prot((void *)UINTPTR_MAX, &current) == -1 && current == 456);
        assert(munmap(map, page) == 0 && munmap(map + page * 2, page) == 0);
    }
    ''')
        print('PASS real Mach protection query, read-only pages, region holes and failed queries')

    else:
        print('SKIP protection export probe: this PR has no caller')

    message = (root / 'build/win32u-unix/message_ios.c').read_text()
    if 'NTSTATUS server_send_hardware_message(' in message:
        env_source = (root / 'build/ntdll-unix/env_ios.c').read_text()
        heads = ['PEB * WINAPI RtlGetCurrentPeb(void)',
                 'HANDLE WINAPI PsGetCurrentProcessId(void)',
                 'HANDLE WINAPI PsGetCurrentThreadId(void)']
        assert all(head in env_source for head in heads), 'Wine 11 guest-state exports are required'
        assert '"$OBJ_DIR/alpc.o"' in (root / 'build/ntdll-unix/build.sh').read_text()
        driver = (root / 'build/win32u-unix/driver_ios.c').read_text()
        assert not re.search(r'(?<![a-z_])send_hardware_message\s*\(', driver)
        assert 'server_send_hardware_message(' in driver
        run_probe('guest-exports.c', '''
    #include <assert.h>
    #include <pthread.h>
    #include <stdint.h>
    #define WINAPI
    typedef void *HANDLE;
    typedef struct { int value; } PEB;
    typedef struct { PEB *Peb; struct { HANDLE UniqueProcess, UniqueThread; } ClientId; } TEB;
    static PEB initial;
    static PEB *peb = &initial;
    static unsigned int pid = 32;
    struct thread_data { unsigned int tid; };
    static _Thread_local struct thread_data native;
    static struct thread_data *get_thread_data(void) { return &native; }
    #define ULongToHandle(value) ((HANDLE)(uintptr_t)(unsigned int)(value))
    static _Thread_local TEB *active_teb;
    static TEB *NtCurrentTeb(void) { return active_teb; }
    ''' + '\n'.join(function(env_source, head) for head in heads) + '''
    static void *check_guest(void *arg)
    {
        uintptr_t id = (uintptr_t)arg;
        native.tid = (unsigned int)id;
        assert(!active_teb && RtlGetCurrentPeb() == &initial);
        assert(PsGetCurrentProcessId() == ULongToHandle(pid));
        assert(PsGetCurrentThreadId() == ULongToHandle(id));
        PEB peb = {0}, other = {0};
        TEB first = { &peb, { (void *)(id * 10), (void *)(id * 10 + 1) } };
        TEB second = { &other, { (void *)(id * 100), (void *)(id * 100 + 1) } };
        for (int i = 0; i < 10000; ++i)
        {
            active_teb = i & 1 ? &first : &second;
            native.tid = (unsigned int)(uintptr_t)active_teb->ClientId.UniqueThread;
            assert(RtlGetCurrentPeb() == active_teb->Peb);
            assert(PsGetCurrentProcessId() == active_teb->ClientId.UniqueProcess);
            assert(PsGetCurrentThreadId() == active_teb->ClientId.UniqueThread);
            /* Wine 11.22 takes the tid from thread_data even if the TEB is stale. */
            native.tid += 4;
            assert(PsGetCurrentThreadId() == ULongToHandle(native.tid));
            assert(PsGetCurrentThreadId() != active_teb->ClientId.UniqueThread);
        }
        return 0;
    }
    int main(void)
    {
        pthread_t first, second;
        assert(!pthread_create(&first, 0, check_guest, (void *)1));
        assert(!pthread_create(&second, 0, check_guest, (void *)2));
        assert(!pthread_join(first, 0));
        assert(!pthread_join(second, 0));
    }
    ''')
        print('PASS Wine 11.22 exports follow guest TEB and native tid changes across threads; ALPC/input build inputs are present')

    if 'static NSString *madeira_vulkan_library(' in bridge:
        win32u = root / 'build/win32u-unix'
        build = (win32u / 'build.sh').read_text()
        for unit, hook in [('vk_bc_emul', 'madeira_vkbc_wrap_sym'), ('vk_gpu_card_ios', 'madeira_vkgpu_wrap_sym')]:
            assert 'compile_one "$BUILD_DIR/' + unit + '.c" "' + unit + '"' in build
            assert 'void *' + hook + '(' in (win32u / (unit + '.c')).read_text()
        vulkan = '''
    #import <Foundation/Foundation.h>
    #include <assert.h>
    #include <dlfcn.h>
    #include <stdio.h>
    #include <string.h>
    #include <unistd.h>
    static const char *setting;
    static BOOL wants_d3d;
    static int madeira_cfg_get(const char *key, char *value, size_t size)
    {
        assert(!strcmp(key, "vulkan"));
        if (!setting) return 0;
        snprintf(value, size, "%s", setting);
        return 1;
    }
    static BOOL madeira_d3d12_vkd3d_wanted(void) { return wants_d3d; }
    static BOOL madeira_d3d11_dxvk_wanted(void) { return wants_d3d; }
    #if MADEIRA_MOLTENVK
    void *madeira_vulkan_symbol(const char *name) { assert(!strcmp(name, "probe")); return (void *)42; }
    #endif
    /* A non-Vulkan symbol passes through the BC wrapper and then the
     * adapter wrapper, including a NULL result with the static route off. */
    static int wrapped;
    static void *madeira_vkbc_wrap_sym(const char *name, void *ptr) {
        assert(!strcmp(name, "probe") && !wrapped); wrapped = 1; return ptr;
    }
    static void *madeira_vkgpu_wrap_sym(const char *name, void *ptr) {
        assert(!strcmp(name, "probe") && wrapped == 1); wrapped = 2; return ptr;
    }
    static char ios_vulkan_token;
    ''' + '\n'.join(function(adapter, head) for head in [
            'int madeira_vulkan_static_available(', 'static void *ios_vulkan_open(',
            'static void *ios_vulkan_sym(', 'static int ios_vulkan_close(',
        ]) + '\n' + function(bridge, 'static NSString *madeira_vulkan_library(') + '''
    int main(void)
    {
        @autoreleasepool {
            NSString *bundle = @"/bundle";
            assert(madeira_vulkan_library(bundle) == nil);
            for (setting = "static"; setting; setting = !strcmp(setting, "static") ? "1" : NULL) {
                NSString *library = madeira_vulkan_library(bundle);
    #if MADEIRA_MOLTENVK
                assert([library isEqualToString:@"madeira-static-moltenvk"]);
                void *handle = ios_vulkan_open("madeira-static-moltenvk", RTLD_NOW);
                assert(handle && ios_vulkan_sym(handle, "probe") == (void *)42);
    #else
                assert(!library && !ios_vulkan_open("madeira-static-moltenvk", RTLD_NOW));
                assert(!ios_vulkan_sym(&ios_vulkan_token, "probe"));
    #endif
                assert(wrapped == 2); wrapped = 0;
                assert(ios_vulkan_close(&ios_vulkan_token) == 0);
            }
            wants_d3d = YES;
            assert([madeira_vulkan_library(bundle) isEqualToString:@"/bundle/gl/libMoltenVK.dylib"]);
            setting = "off";
            assert(!madeira_vulkan_library(bundle));
            setting = "moltenvk";
            assert([madeira_vulkan_library(bundle) isEqualToString:@"/bundle/gl/libMoltenVK.dylib"]);
            setting = "kosmickrisp";
            assert([madeira_vulkan_library(bundle) isEqualToString:@"/bundle/gl/libvulkan_kosmickrisp.dylib"]);
            setting = "gl/libvulkan_kosmickrisp-26.2.4.dylib";
            assert([madeira_vulkan_library(bundle) isEqualToString:@"/bundle/gl/libvulkan_kosmickrisp-26.2.4.dylib"]);
            setting = "gl/custom.dylib";
            assert([madeira_vulkan_library(bundle) isEqualToString:@"/bundle/gl/custom.dylib"]);
            setting = "/custom.dylib";
            assert([madeira_vulkan_library(bundle) isEqualToString:@"/custom.dylib"]);
        }
    }
    '''
        for flags in [[], ['-DMADEIRA_MOLTENVK=0'], ['-DMADEIRA_MOLTENVK=1']]:
            run_probe('vulkan.m', vulkan, [*flags, '-fobjc-arc', '-framework', 'Foundation'])
        print('PASS real Vulkan bridge/native linkage with absent, zero and enabled static-backend flags')

    else:
        print('SKIP optional Vulkan bridge probe: this PR has no Vulkan route')

    if (root / 'app/Madeira/PhonePointer.m').exists():
        sdk = subprocess.check_output(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], text=True).strip()
        obj = folder / 'PhonePointer.o'
        subprocess.run(['xcrun', 'clang', '-target', 'arm64-apple-ios18.0', '-isysroot', sdk,
                        '-fobjc-arc', '-c', str(root / 'app/Madeira/PhonePointer.m'), '-o', str(obj)], check=True)
        symbols = subprocess.check_output(['xcrun', 'nm', '-gU', str(obj)], text=True)
        for name in ['madeira_phone_pointer_setup', 'madeira_phone_pointer_status']:
            assert re.search(r'\bT _' + name + r'$', symbols, re.M), name
        print('PASS PhonePointer compiles for iOS and exports both app entry points')

    else:
        print('SKIP iPhone pointer probe: this PR has no PhonePointer source')
