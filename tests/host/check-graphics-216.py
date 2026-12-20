#!/usr/bin/env python3
"""Graphics compatibility paths with synthetic Mach-O and worker fixtures."""
import os
from pathlib import Path
import runpy
import shutil
import struct
import subprocess
import tempfile
import unittest
from unittest.mock import patch
import zipfile

ROOT = Path(__file__).resolve().parents[2]
runtime = runpy.run_path(str(ROOT / 'tools/build/runtime-components.py'))
check_binary = runtime['check_binary']


class GraphicsTests(unittest.TestCase):
    def setUp(self):
        self.graphics = g = runtime['load_packaging_tool']('graphics-216')
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.bundle = self.root / 'Madeira.app'
        self.bundle.mkdir()
        self.ipa = self.root / 'source.ipa'
        self.payload = {}
        for src, (dest, _, _) in g.FILES.items():
            data = src.encode()
            if dest.endswith('.dylib'):
                data = struct.pack('<14I', 0xfeedfacf, 0x100000c, 0, 6, 1, 24, 0, 0, 0x32, 24, 2, 0, 0, 0) + data
            self.payload[src] = data
            g.FILES[src] = dest, len(data), g.digest(data)
        settings = patch.dict(os.environ, {g.ENV: str(self.ipa)})
        settings.start()
        self.addCleanup(settings.stop)

    def archive(self, files):
        with zipfile.ZipFile(self.ipa, 'w') as archive:
            for name, data in files.items():
                archive.writestr(self.graphics.PREFIX + name, data)

    def test_graphics_product(self):
        g = self.graphics
        self.archive(dict(self.payload, ignored=b'never copied'))
        with patch.object(g.subprocess, 'run') as sign:
            hashes = g.stage(self.bundle, check_binary)
        self.assertEqual(sign.call_count, 4)
        self.assertEqual(set(hashes), {dest for dest, _, _ in g.FILES.values()})
        actual = {p.relative_to(self.bundle).as_posix(): p.read_bytes()
                  for p in self.bundle.rglob('*') if p.is_file()}
        self.assertEqual(actual, {g.FILES[src][0]: data for src, data in self.payload.items()})
        self.archive(actual)
        with zipfile.ZipFile(self.ipa) as archive:
            self.assertFalse(g.validate(archive, hashes, check_binary))
            with patch.dict(os.environ, {g.ENV: ''}), self.assertRaisesRegex(ValueError, 'unexpected'):
                g.validate(archive, hashes, check_binary)
            with self.assertRaisesRegex(ValueError, 'checksum'):
                g.validate(archive, dict.fromkeys(hashes, 'invalid'), check_binary)

    def test_opt_in_and_stale_resources(self):
        g = self.graphics
        with patch.dict(os.environ, {g.ENV: ''}):
            self.assertEqual(g.stage(self.bundle, check_binary), {})
            dest = self.bundle / next(iter(g.FILES.values()))[0]
            dest.parent.mkdir()
            dest.write_bytes(b'stale')
            with self.assertRaisesRegex(ValueError, 'unexpected existing'):
                g.stage(self.bundle, check_binary)

    def test_validate_entire_source_before_copy(self):
        g = self.graphics
        last = list(self.payload)[-1]
        for data in [dict(self.payload, **{last: b'x' * len(self.payload[last])}),
                     dict(self.payload, **{last.upper(): b'duplicate'}),
                     {name: data for name, data in self.payload.items() if name != last}]:
            self.archive(data)
            with self.assertRaises(ValueError):
                g.stage(self.bundle, check_binary)
            self.assertFalse(list(self.bundle.iterdir()))

    def test_version_choices(self):
        ui = (ROOT / 'app/Madeira/Library.swift').read_text()
        converter = (ROOT / 'madeira-d3d12/src/unix/madeira_ir_unix.mm').read_text()
        self.assertIn('env.MADEIRA_MSC_403', ui)
        self.assertIn('getenv("MADEIRA_MSC_403")', converter)
        self.assertIn('d3d12/libmetalirconverter-4.0.3.dylib', converter)
        self.assertIn('if Self.hasOldKrisp || vulkan == Self.oldKrisp', ui)
        for dest, _, _ in self.graphics.FILES.values():
            if dest.endswith('.dylib'):
                self.assertIn(dest, ui)
                self.assertFalse(any(runtime['owns'](name, dest) for name in runtime['CONTRACT']))


class DrainTests(unittest.TestCase):
    source = (ROOT / 'madeira-d3d12/src/pe/madeira_d3d12.c').read_text()

    def test_worker_handoff(self):
        for stage in ('fence', 'retire'):
            begin = self.source.index(f'HANDLE worker = mad_drain_handle(d->{stage}_thread);')
            end = self.source.index(f'mad_watch_drain(worker, "{stage}", pending);', begin)
            handoff = self.source[begin:end]
            self.assertLess(handoff.index(f'd->{stage}_quit = 1;'), handoff.index(f'SetEvent(d->{stage}_wake);'))
            self.assertLess(handoff.index(f'SetEvent(d->{stage}_wake);'), handoff.index('LeaveCriticalSection'))
            self.assertNotIn('mad_device_destroy', handoff)
            self.assertNotIn('WaitForSingleObject', handoff)
            self.assertNotIn('d->', handoff.split('LeaveCriticalSection(&d->fence_lock);')[-1])

    def test_shutdown_timeout(self):
        cc = shutil.which('cc') or shutil.which('clang') or shutil.which('gcc')
        if not cc:
            self.skipTest('no host C compiler')
        watch = self.source[self.source.index('struct mad_drain_watch {'):self.source.index('/* ml1061: ASYNCHRONOUS FENCES.')]
        harness = r'''
#include <assert.h>
#include <stdlib.h>
#include <string.h>
#include <stdint.h>
typedef void *HANDLE;
typedef void *HMODULE;
typedef const char *LPCSTR;
typedef unsigned DWORD;
#define WINAPI
#define WAIT_TIMEOUT 258
#define FALSE 0
#define SYNCHRONIZE 1
#define GET_MODULE_HANDLE_EX_FLAG_FROM_ADDRESS 4
#define WORKER ((HANDLE)1)
#define COPY ((HANDLE)2)
#define THREAD ((HANDLE)3)
#define MODULE ((HANDLE)4)
static int fail, status, log_count, module_refs, duplicate, running, disabled;
static DWORD (*observer)(void *);
static void *argument;
static void d3d12_log(const char *message, const char *stage, unsigned pending) {
    assert(strstr(message, "ml-erE343") && !strcmp(stage, "retire") && pending == 9);
    ++log_count;
}
static DWORD GetEnvironmentVariableA(const char *key, char *value, DWORD size) {
    assert(!strcmp(key, "MADEIRA_D3D12_DEV_LEAK_ON_HANG") && size > 1);
    value[0] = '0';
    return disabled;
}
static HANDLE GetCurrentProcess(void) { return (HANDLE)5; }
static int DuplicateHandle(HANDLE a, HANDLE src, HANDLE b, HANDLE *dest, DWORD rights, int inherit, DWORD flags) {
    assert(a == b && src == WORKER && rights == SYNCHRONIZE && !inherit && !flags);
    if (fail == 1) return 0;
    ++duplicate; *dest = COPY; return 1;
}
static int GetModuleHandleExA(DWORD flags, LPCSTR addr, HMODULE *module) {
    if (fail == 2) return 0;
    ++module_refs; *module = MODULE; return 1;
}
static HANDLE CreateThread(void *a, int b, DWORD (*fn)(void *), void *arg, int flags, void *tid) {
    if (fail == 3) return NULL;
    observer = fn; argument = arg; ++running; return THREAD;
}
static DWORD WaitForSingleObject(HANDLE handle, DWORD ms) {
    assert(handle == COPY && duplicate == 1 && ms == 10000);
    return status;
}
static void CloseHandle(HANDLE handle) {
    if (handle == COPY) --duplicate;
    else { assert(handle == THREAD); --running; }
}
static void FreeLibrary(HMODULE module) { assert(module == MODULE); --module_refs; }
#define FreeLibraryAndExitThread(m, result) do { FreeLibrary(m); return result; } while (0)
''' + watch + r'''
int main(void) {
    for (disabled = 0; disabled <= 1; ++disabled) {
        for (fail = 0; fail <= 3; ++fail) {
            for (int j = 0; j < 2; ++j) {
                status = j ? WAIT_TIMEOUT : 0;
                log_count = 0;
                observer = NULL;
                mad_watch_drain(mad_drain_handle(WORKER), "retire", 9);
                assert(!log_count && !running);
                assert(!!observer == (!disabled && !fail));
                if (observer) observer(argument);
                assert(log_count == (j && !disabled && !fail));
                assert(!module_refs && !duplicate);
            }
        }
    }
    return 0;
}
'''
        with tempfile.TemporaryDirectory() as tmp:
            src, exe = Path(tmp) / 'watch.c', Path(tmp) / ('watch.exe' if os.name == 'nt' else 'watch')
            src.write_text(harness)
            subprocess.run([cc, '-std=c11', str(src), '-o', str(exe)], check=True)
            subprocess.run([str(exe)], check=True, timeout=10)


if __name__ == '__main__':
    unittest.main()
