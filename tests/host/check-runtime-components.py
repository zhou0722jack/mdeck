#!/usr/bin/env python3
"""Exercise runtime cache boundaries, package completeness, and source isolation."""
import importlib.util
from itertools import product
import json
import os
import plistlib
from unittest.mock import patch
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile

ROOT = Path(__file__).resolve().parents[2]
spec = importlib.util.spec_from_file_location('runtime', ROOT / 'tools/build/runtime-components.py')
runtime = importlib.util.module_from_spec(spec)
spec.loader.exec_module(runtime)


def pe(machine, imports=(), delayed=()):
    data = bytearray(1024)
    data[:2] = b'MZ'
    struct.pack_into('<I', data, 0x3c, 64)
    data[64:68] = b'PE\0\0'
    struct.pack_into('<HH', data, 68, machine, 1)
    struct.pack_into('<HH', data, 84, 240, 0x2000)
    struct.pack_into('<H', data, 88, 0x20b)
    struct.pack_into('<I', data, 88 + 108, 16)
    struct.pack_into('<IIII', data, 88 + 240 + 8, 512, 0x1000, 512, 512)
    if imports:
        struct.pack_into('<II', data, 88 + 112 + 8, 0x1000, (len(imports) + 1) * 20)
        for index, name in enumerate(imports):
            offset = 256 + index * 64
            struct.pack_into('<I', data, 512 + index * 20 + 12, 0x1000 + offset)
            data[512 + offset:512 + offset + len(name) + 1] = name.encode() + b'\0'
    if delayed:
        struct.pack_into('<II', data, 88 + 112 + 13 * 8, 0x1080, (len(delayed) + 1) * 32)
        for index, name in enumerate(delayed):
            offset = 256 + (len(imports) + index) * 64
            struct.pack_into('<II', data, 640 + index * 32, 1, 0x1000 + offset)
            data[512 + offset:512 + offset + len(name) + 1] = name.encode() + b'\0'
    return bytes(data)


def macho(platform=2, filetype=6, dependency=None):
    commands = struct.pack('<6I', 0x32, 24, platform, 0, 0, 0)
    if dependency:
        name = dependency.encode() + b'\0'
        length = (24 + len(name) + 7) // 8 * 8
        command = struct.pack('<6I', 0xc, length, 24, 0, 0, 0) + name
        commands += command.ljust(length, b'\0')
    return struct.pack('<8I', 0xfeedfacf, 0x100000c, 0, filetype, 2 if dependency else 1,
                       len(commands), 0, 0) + commands


def dxmt_d3d9():
    data = bytearray(pe(0xaa64, ['winemetal.dll'])) + bytearray(1024)
    struct.pack_into('<IIII', data, 88 + 240 + 8, 1536, 0x1000, 1536, 512)
    struct.pack_into('<II', data, 88 + 112, 0x1200, 768)
    exports = runtime.D3D9_EXPORTS
    struct.pack_into('<6I', data, 1024 + 16, 1, 32, len(exports), 0x1240, 0x12c0, 0x1300)
    pos = 1320
    for j, (name, ordinal) in enumerate(exports.items()):
        struct.pack_into('<I', data, 1088 + 4 * (ordinal - 1), 0x1100)
        struct.pack_into('<I', data, 1216 + 4 * j, pos - 512 + 0x1000)
        struct.pack_into('<H', data, 1280 + 2 * j, ordinal - 1)
        data[pos:pos + len(name)] = name.encode()
        pos += len(name) + 1
    return bytes(data) + b'MADEIRA_D3D9_DESKTOP_MODE\0'


def fixture(path):
    if path == 'aarch64-windows/d3d9.dll':
        return dxmt_d3d9()
    if path.endswith('.dylib'):
        return macho()
    if path.endswith(('.dll', '.exe', '.com', '.drv')):
        machine = 0xaa64 if path.startswith(('aarch64-windows/', 'vulkan/aarch64-windows/')) else 0x8664
        if path.startswith('openal/i386-windows/'):
            machine = 0x14c
        return pe(machine)
    return b'notice or version\n'


class RuntimeTests(unittest.TestCase):
    def setUp(self):
        env = patch.dict(os.environ, MADEIRA_OBELISK_PAYLOAD='', MADEIRA_GRAPHICS_216_IPA='')
        env.start()
        self.addCleanup(env.stop)
        self.tmp = tempfile.TemporaryDirectory(prefix='madeira-runtime-')
        self.root = Path(self.tmp.name)
        self.previous = runtime.ROOT
        runtime.ROOT = self.root
        subprocess.run(['git', 'init', '-q', str(self.root)], check=True)
        self.git('config', 'user.name', 'Runtime fixture')
        self.git('config', 'user.email', 'runtime@example.invalid')
        for name, entry in runtime.CONTRACT.items():
            for path in entry['required'] + entry.get('prebuilt', []) + sorted(runtime.extra_paths(entry)):
                self.write('app/Madeira/' + path, fixture(path))
        self.write('tools/build/runtime-components.py', b'coordinator')
        self.write('tools/check-wine-media-dlls.py', (ROOT / 'tools/check-wine-media-dlls.py').read_bytes())
        self.write('build/madeira-dock/build.sh', b'dock recipe')
        self.write('build/windows-runtime/build.sh', b'windows recipe')
        self.write('build/moltenvk-ios/build.sh', b'moltenvk recipe')
        self.write('build/mesa-ios/build.sh', b'zink recipe')
        self.write('build/mesa-d3d12/build.sh', b'mesa d3d12 recipe')
        self.write('build/dxvk/build.sh', b'vulkan recipe')
        self.write('build/mesa-ios/build-kosmickrisp.sh', b'kosmic recipe')
        self.git('add', '.')
        self.git('commit', '-qm', 'fixture')
        sha = self.git('rev-parse', 'HEAD')
        for pin in ['wine', 'FEX', 'dxmt', 'madeira-dock']:
            self.git('update-index', '--add', '--cacheinfo', f'160000,{sha},{pin}')
        self.git('commit', '-qm', 'pins')
        self.sdk = 'sdk-fixture'

    def tearDown(self):
        runtime.ROOT = self.previous
        self.tmp.cleanup()

    def git(self, *args):
        return subprocess.check_output(['git', '-C', str(self.root), *args], text=True).strip()

    def write(self, path, data):
        dest = self.root / path
        dest.parent.mkdir(parents=True, exist_ok=True)
        dest.write_bytes(data)
        return dest

    def snapshots(self):
        return {name: runtime.snapshot(name, self.sdk) for name in runtime.CONTRACT}

    def ipa(self):
        bundle = self.root / 'app/Madeira'
        runtime.bundle_manifest(bundle, self.sdk)
        self.write('app/Madeira/Madeira', macho(filetype=2))
        for path in ['prefix-template.tar.gz', 'i386-windows/ntdll.dll']:
            self.write('app/Madeira/' + path, b'app fixture')
        dll = bytearray(pe(0x8664))
        struct.pack_into('<II', dll, 88 + 112 + 32, len(dll), 16)
        dll += struct.pack('<IHH8s', 16, 0x200, 2, b'fixture')
        for name in runtime.load_vcruntime().FILES:
            self.write('app/Madeira/x86_64-vcruntime/' + name, dll)
        ipa = self.root / 'test.ipa'
        with zipfile.ZipFile(ipa, 'w') as archive:
            for path in bundle.rglob('*'):
                if path.is_file():
                    archive.write(path, 'Payload/Madeira.app/' + path.relative_to(bundle).as_posix())
        return ipa

    def test_d3d9_native_dxmt_contract(self):
        path = 'aarch64-windows/d3d9.dll'
        data = fixture(path)
        runtime.check_binary(path, data)
        bad_ordinals = bytearray(data)
        struct.pack_into('<I', bad_ordinals, 1024 + 16, 2)
        for bad in (pe(0xaa64, ['wined3d.dll']), data.replace(b'DESKTOP_MODE', b'OLD_MODE'),
                    bytes(bad_ordinals), data.replace(b'winemetal.dll', b'wined3d.dll')):
            with self.assertRaisesRegex(ValueError, 'DXMT D3D9'):
                runtime.check_binary(path, bad)
        self.assertEqual(runtime.missing_imports({'d3d9.dll': data}), {'winemetal.dll'})
        self.assertIn('aarch64-windows/winemetal.dll', runtime.CONTRACT['windows']['required'])

    def test_urlmon_native_import(self):
        parts = json.loads((ROOT / 'build/windows-runtime/parts.json').read_text())
        files = {'urlmon.dll': pe(0xaa64, ['iertutil.dll'])}
        self.assertEqual(runtime.missing_imports(files), {'iertutil.dll'})
        self.assertIn('aarch64-windows/iertutil.dll', parts['wine_imports']['outputs'])
        files['iertutil.dll'] = pe(0xaa64)
        self.assertFalse(runtime.missing_imports(files))

    def test_missing_runtime_imports_are_rejected(self):
        files = {'caller.dll': pe(0x8664, ['needed.dll']), 'apisetschema.dll': pe(0x8664)}
        self.assertEqual(runtime.missing_imports(files), {'needed.dll'})
        files['needed.dll'] = pe(0x8664)
        self.assertEqual(runtime.missing_imports(files), set())
        files['caller.dll'] = pe(0x8664, ['api-ms-win-example.dll'])
        self.assertEqual(runtime.missing_imports(files), set())
        del files['apisetschema.dll']
        self.assertEqual(runtime.missing_imports(files), {'api-ms-win-example.dll'})

    def test_crt_startup_dependencies_stay_delayed(self):
        dependencies = ['advapi32.dll', 'user32.dll']
        for arch, machine in [('arm64ec', 0xa641), ('aarch64', 0xaa64)]:
            for name in ['ucrtbase.dll', 'msvcrt.dll']:
                path = f'{arch}-windows/{name}'
                runtime.check_binary(path, pe(machine, delayed=dependencies))
                for dependency in dependencies:
                    with self.subTest(path=path, dependency=dependency):
                        with self.assertRaisesRegex(ValueError, 'CRT startup dependency'):
                            runtime.check_binary(path, pe(machine, [dependency]))
            runtime.check_binary(f'{arch}-windows/d2d1.dll', pe(machine, dependencies))

    def test_bad_crt_is_rejected_from_cache_and_ipa_with_valid_checksums(self):
        path = 'arm64ec-windows/ucrtbase.dll'
        self.write('app/Madeira/' + path, pe(0xa641))
        self.write('app/Madeira/arm64ec-windows/user32.dll', pe(0xa641))
        self.snapshots()
        ipa = self.ipa()
        bad = pe(0xa641, ['user32.dll'])
        cache = self.root / '.runtime-cache/windows'
        (cache / 'files' / path).write_bytes(bad)
        manifest = json.loads((cache / 'manifest.json').read_text())
        manifest['files'][path] = runtime.digest(bad)
        (cache / 'manifest.json').write_text(json.dumps(manifest))
        with self.assertRaisesRegex(ValueError, 'CRT startup dependency'):
            runtime.stage('windows', self.sdk)
        with zipfile.ZipFile(ipa) as archive:
            files = {p: archive.read(p) for p in archive.namelist()}
        prefix = 'Payload/Madeira.app/'
        manifest = json.loads(files[prefix + runtime.MANIFEST])
        manifest['components']['windows']['files'][path] = runtime.digest(bad)
        files[prefix + runtime.MANIFEST] = json.dumps(manifest).encode()
        files[prefix + path] = bad
        with zipfile.ZipFile(ipa, 'w') as archive:
            for name, data in files.items():
                archive.writestr(name, data)
        with self.assertRaisesRegex(ValueError, 'CRT startup dependency'):
            runtime.validate_ipa(ipa, self.sdk)

    def test_wine_targets_include_required_dlls_absent_from_old_farms(self):
        spec = importlib.util.spec_from_file_location('targets', ROOT / 'build/windows-runtime/targets.py')
        targets = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(targets)
        targets.ROOT = self.root
        self.write('tools/build/runtime-components.json',
                   (ROOT / 'tools/build/runtime-components.json').read_bytes())
        required = {Path(p).stem for p in runtime.CONTRACT['windows']['required']
                    if p.startswith('arm64ec-windows/') and p.endswith('.dll')}
        for name in sorted(required | {'ntdll', 'kernelbase', 'explorerframe', 'wow64', 'wow64win', 'dbgcore'}):
            self.write(f'wine/dlls/{name}/Makefile.in', f'MODULE = {name}.dll\n'.encode())
        self.write('wine/dlls/d3d9/Makefile.in', b'MODULE = d3d9.dll\n')
        for arch in ['arm64ec', 'aarch64']:
            selected = targets.targets(arch, {'d3d9.dll', 'kernelbase.dll', 'winemetal.dll'})
            self.assertEqual([name for _, name, _ in selected], ['kernelbase.dll'])
        self.assertEqual(targets.targets('arm64ec', {'d3d9-wined3d.dll'})[0][2], 'd3d9')
        (self.root / 'app/Madeira/arm64ec-windows/explorerframe.dll').unlink()
        self.assertIn(('dlls/explorerframe/arm64ec-windows/explorerframe.dll',
                       'explorerframe.dll', 'explorerframe'), targets.targets('arm64ec'))
        self.write('wine/dlls/crtdll/Makefile.in', b'MODULE = crtdll.dll\nENABLE_ARCHS = i386\n')
        selected = targets.targets('arm64ec', {'crtdll.dll', 'kernelbase.dll'})
        self.assertEqual([name for _, name, _ in selected], ['kernelbase.dll'])
        (self.root / 'app/Madeira/arm64ec-windows/crtdll.dll').unlink()
        with self.assertRaisesRegex(ValueError, 'Missing versioned'):
            targets.targets('arm64ec', {'crtdll.dll', 'kernelbase.dll'})
        selected = targets.targets('arm64ec', {'kernelbase.dll'})
        self.assertEqual([name for _, name, _ in selected], ['kernelbase.dll'])
        (self.root / 'wine/dlls/explorerframe/Makefile.in').unlink()
        with self.assertRaises(ValueError):
            targets.targets('arm64ec')

    def test_prebuilt_legacy_dll_cannot_be_replaced_by_cache(self):
        manifest = self.snapshots()['windows']
        path = 'arm64ec-windows/crtdll.dll'
        self.assertIn(path, runtime.CONTRACT['windows']['prebuilt'])
        cache = runtime.cache_dir('windows') / 'files'
        changed = pe(0x8664) + b'different'
        (cache / path).write_bytes(changed)
        manifest['files'][path] = runtime.digest(changed)
        with self.assertRaisesRegex(ValueError, 'prebuilt differs from source'):
            runtime.validate_manifest('windows', manifest, lambda p: (cache / p).read_bytes(), self.sdk)

    def test_cache_round_trip_and_dock_ownership(self):
        snapshots = self.snapshots()
        self.assertNotIn('arm64ec-windows/dockhost.exe', snapshots['windows']['files'])
        for name in runtime.CONTRACT:
            runtime.stage(name, self.sdk)
        path = self.root / '.runtime-cache/dock/files/arm64ec-windows/dockhost.exe'
        path.write_bytes(pe(0x8664) + b'corrupt')
        original = (self.root / 'app/Madeira/arm64ec-windows/dockhost.exe').read_bytes()
        with self.assertRaises(ValueError):
            runtime.stage('dock', self.sdk)
        self.assertEqual(original, (self.root / 'app/Madeira/arm64ec-windows/dockhost.exe').read_bytes())

    def test_cache_hit_and_failed_rebuild(self):
        runtime.snapshot('dock', self.sdk)
        with patch.dict(os.environ, MADEIRA_RUNTIME_REUSE='1'):
            with patch.object(runtime, 'stage', return_value={}), patch.object(runtime.subprocess, 'run') as run:
                runtime.build('dock', self.sdk)
                run.assert_not_called()
            cache = self.root / '.runtime-cache/dock/manifest.json'
            previous = cache.read_bytes()
            with patch.object(runtime, 'stage', side_effect=ValueError('changed SDK')), patch.object(runtime.subprocess, 'run', side_effect=subprocess.CalledProcessError(86, 'builder')):
                with self.assertRaises(subprocess.CalledProcessError):
                    runtime.build('dock', 'changed SDK')
            self.assertEqual(previous, cache.read_bytes())

    def test_required_files_architecture_and_platform(self):
        snapshots = self.snapshots()
        bundle = self.root / 'app/Madeira'
        for name, entry in runtime.CONTRACT.items():
            for path in entry['required']:
                file = bundle / path
                data = file.read_bytes()
                file.unlink()
                with self.assertRaises(ValueError, msg=path):
                    runtime.validate_manifest(name, snapshots[name], lambda p: runtime.read_regular(bundle, p), self.sdk)
                file.write_bytes(data)
        for path in ['arm64ec-windows/dockhost.exe', 'aarch64-windows/wow64.dll',
                     'vulkan/arm64ec-windows/d3d12.dll', 'compat/love/lua51.dll']:
            with self.assertRaises(ValueError):
                runtime.check_binary(path, pe(0x14c))
        for platform in [1, 7]:
            with self.assertRaises(ValueError):
                runtime.check_binary('gl/libOSMesa.dylib', macho(platform))
        with self.assertRaises(ValueError):
            runtime.check_binary('gl/libOSMesa.dylib', macho()[:40])

    def test_optional_farm_stays_separate_and_complete(self):
        paths = runtime.extra_paths(runtime.CONTRACT['windows'])
        self.assertEqual(len(paths), 279)
        self.assertEqual(sum(p.endswith('.exe') for p in paths), 76)
        self.assertIn(runtime.EXTRA_PREFIX + 'msiexec.exe', paths)
        self.assertEqual(sum(p.startswith('nls/extra/') for p in runtime.CONTRACT['windows']['required']), 25)
        manifest = self.snapshots()['windows']
        bundle = self.root / 'app/Madeira'
        def verify():
            runtime.validate_manifest('windows', manifest, lambda p: runtime.read_regular(bundle, p), self.sdk)
        path = runtime.EXTRA_PREFIX + 'msiexec.exe'
        original = manifest['files'].pop(path)
        with self.assertRaisesRegex(ValueError, 'required runtime'):
            verify()
        manifest['files'][path] = original
        p = 'arm64ec-windows/example.dll'
        payload = pe(0x8664, ['activeds.dll'])
        self.write('app/Madeira/' + p, payload)
        manifest['files'][p] = runtime.digest(payload)
        with self.assertRaisesRegex(ValueError, 'missing imported DLLs'):
            verify()
        del manifest['files'][p]
        payload = pe(0x8664, ['absent.dll'])
        self.write('app/Madeira/' + path, payload)
        manifest['files'][path] = runtime.digest(payload)
        with self.assertRaisesRegex(ValueError, 'arm64ec with extras'):
            verify()
        for p, machine in [('vulkan/aarch64-windows/winevulkan.dll', 0x8664),
                           ('openal/i386-windows/OpenAL32.dll', 0x8664),
                           ('arm64ec-windows/chcp.com', 0x14c),
                           ('arm64ec-windows/SDL3.dll', 0xaa64)]:
            with self.assertRaisesRegex(ValueError, 'architecture'):
                runtime.check_binary(p, pe(machine))

    def test_partial_fex_configure_is_retried(self):
        for arch, target, dll in [('arm64ec', 'arm64ecfex', 'libarm64ecfex.dll'),
                                  ('wow64', 'wow64fex', 'libwow64fex.dll')]:
            relative = f'build/fex-{arch}/build.sh'
            script = self.write(relative, (ROOT / relative).read_bytes())
            self.write('build/fex-patches/apply.sh', (ROOT / 'build/fex-patches/apply.sh').read_bytes())
            self.write(f'FEX/build-{arch}/CMakeCache.txt', b'partial configure')
            binary = self.root / f'FEX/build-{arch}/Bin/{dll}'
            cmake = self.write('bin/cmake', b'#!/bin/sh\nset -eu\n'
                b'if [ "$1" = -S ]; then touch "$CONFIGURED"; '
                b'else test -f "$CONFIGURED"; mkdir -p "$(dirname "$BINARY")"; echo binary > "$BINARY"; fi\n')
            cmake.chmod(0o755)
            (self.root / 'app/Madeira/aarch64-windows').mkdir(parents=True, exist_ok=True)
            subprocess.run(['bash', str(script)], cwd=self.root,
                           env=dict(os.environ, PATH=str(cmake.parent) + os.pathsep + os.environ['PATH'],
                                    CONFIGURED=str(self.root / f'{arch}.configured'), BINARY=str(binary)),
                           check=True, capture_output=True)
            self.assertTrue(binary.is_file())

    def test_wine_temporary_edits_preserve_local_source_on_failure(self):
        script = self.write('build/wine-pe/build-modules.sh',
                            (ROOT / 'build/wine-pe/build-modules.sh').read_bytes())
        source = self.write('wine/dlls/example/Makefile.in',
                            b'MODULE = example.dll\nIMPORTS = kernel32\nDELAYIMPORTS = kernel32\n# local edit\n')
        original = source.read_bytes()
        crt_sources = []
        for name in ['msvcrt', 'ucrtbase', 'msvcr100']:
            parent = '' if name == 'msvcrt' else 'PARENTSRC = ../msvcrt\n'
            crt_sources.append(self.write(f'wine/dlls/{name}/Makefile.in',
                f'MODULE = {name}.dll\nIMPORTS = ntdll\nDELAYIMPORTS = advapi32 user32\n{parent}'.encode()))
            self.write(f'wine/build-arm64ec/dlls/{name}/arm64ec-windows/{name}.dll', b'old eager link')
        for name in ['advapi32', 'user32']:
            self.write(f'app/Madeira/arm64ec-windows/{name}.dll', pe(0x8664))
        crt_originals = {path: path.read_bytes() for path in crt_sources}
        self.write('wine/build-arm64ec/config.status', b'configured')
        self.write('app/Madeira/arm64ec-windows/kernel32.dll', pe(0x8664))
        strip = self.write('toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin/arm64ec-w64-mingw32-strip',
                           b'#!/bin/sh\nexit 0\n')
        strip.chmod(0o755)
        make = self.write('bin/make', b'''#!/bin/sh
set -eu
for name in msvcrt ucrtbase msvcr100; do
    grep -q '^DELAYIMPORTS = advapi32 user32$' "$WINE_FIXTURE_ROOT/wine/dlls/$name/Makefile.in"
    test ! -f "$WINE_FIXTURE_ROOT/wine/build-arm64ec/dlls/$name/arm64ec-windows/$name.dll"
done
if grep -q '^DELAYIMPORTS' "$WINE_FIXTURE_ROOT/wine/dlls/example/Makefile.in"; then exit 87; fi
exit 86
''')
        make.chmod(0o755)
        result = subprocess.run(['bash', str(script), 'example', 'msvcrt', 'ucrtbase', 'msvcr100'], cwd=self.root,
                                env=dict(os.environ, UNDELAY='1', WINE_FIXTURE_ROOT=str(self.root),
                                         PATH=str(make.parent) + os.pathsep + os.environ['PATH']),
                                capture_output=True)
        self.assertEqual(result.returncode, 86, result.stderr)
        self.assertEqual(original, source.read_bytes())
        self.assertEqual(crt_originals, {path: path.read_bytes() for path in crt_sources})

    def test_rebuilt_outputs_do_not_change_source_key(self):
        before = runtime.input_key('windows', self.sdk)
        self.write('app/Madeira/aarch64-windows/clock.exe', pe(0xaa64) + b'rebuilt')
        self.write('app/Madeira/arm64ec-windows/kernelbase.dll', pe(0x8664) + b'rebuilt')
        self.assertEqual(before, runtime.input_key('windows', self.sdk))
        fixture_path = runtime.CONTRACT['windows']['prebuilt'][0]
        self.write('app/Madeira/' + fixture_path, fixture(fixture_path) + b'changed fixture')
        self.assertNotEqual(before, runtime.input_key('windows', self.sdk))

    def test_native_dependency_and_command_bounds(self):
        for dependency, valid in [('/opt/homebrew/lib/libhost.dylib', False),
                                  ('@rpath/libmissing.dylib', False),
                                  ('/usr/lib/libSystem.B.dylib', True),
                                  ('@rpath/libMoltenVK.dylib', True)]:
            data = macho(dependency=dependency)
            if valid:
                runtime.check_binary('gl/libOSMesa.dylib', bytes(data))
            else:
                with self.assertRaises(ValueError):
                    runtime.check_binary('gl/libOSMesa.dylib', bytes(data))
        data = bytearray(macho())
        struct.pack_into('<I', data, 16, 2)
        with self.assertRaises(ValueError):
            runtime.check_binary('gl/libOSMesa.dylib', bytes(data))

    def test_unsafe_paths_unknown_owners_wrong_keys_and_symlinks(self):
        snapshot = runtime.snapshot('dock', self.sdk)
        bundle = self.root / 'app/Madeira'
        for path in ['../escape', '/absolute', 'arm64ec-windows/../escape', 'a\\b', '']:
            with self.assertRaises(ValueError):
                runtime.safe_path(path)
        for key, value in [('key', 'wrong'), ('schema', 99), ('files', {})]:
            broken = dict(snapshot, **{key: value})
            with self.assertRaises(ValueError):
                runtime.validate_manifest('dock', broken, lambda p: runtime.read_regular(bundle, p), self.sdk)
        extra = dict(snapshot, files=dict(snapshot['files'], **{'other/file': 'ignored'}))
        with self.assertRaises(ValueError):
            runtime.validate_manifest('dock', extra, lambda p: b'notice', self.sdk)
        path = bundle / 'arm64ec-windows/dockhost.exe'
        outside = self.write('outside.exe', path.read_bytes())
        path.unlink()
        path.symlink_to(outside)
        with self.assertRaises(ValueError):
            runtime.stage('dock', self.sdk)

    def test_executable_and_debug_library_must_agree(self):
        mono = macho(filetype=2)
        split = macho(filetype=2, dependency='@rpath/Madeira.debug.dylib')
        prefix = 'Payload/Madeira.app/'
        for name, main, lib, valid in [
            ('monolithic', mono, None, True), ('split', split, macho(), True),
            ('missing', split, None, False), ('stale', mono, macho(), False),
            ('empty', split, b'', False), ('wrong type', macho(), None, False),
            ('simulator', macho(platform=7, filetype=2), None, False),
            ('invalid', b'bad', None, False),
        ]:
            with self.subTest(name=name), zipfile.ZipFile(self.root / 'app.ipa', 'w') as archive:
                archive.writestr(prefix + 'Madeira', main)
                if lib is not None:
                    archive.writestr(prefix + 'Madeira.debug.dylib', lib)
                if valid:
                    runtime.validate_app_executable(archive, prefix)
                else:
                    with self.assertRaises(ValueError):
                        runtime.validate_app_executable(archive, prefix)

    @unittest.skipUnless(shutil.which('xcrun'), 'requires Apple command-line tools')
    def test_signed_device_executable(self):
        # Exercise the production signature and Mach-O checks on an iOS binary
        # before the complete app and runtime libraries are built.
        app = self.root / 'Madeira.app'
        app.mkdir()
        binary = app / 'Madeira'
        (app / 'Info.plist').write_bytes(plistlib.dumps({
            'CFBundleExecutable': 'Madeira',
            'CFBundlePackageType': 'APPL', 'CFBundleIdentifier': 'com.mdeck.preflight',
            'CFBundleVersion': '1', 'MinimumOSVersion': '18.0',
        }))
        sdk = subprocess.check_output(['xcrun', '--sdk', 'iphoneos', '--show-sdk-path'], text=True).strip()
        subprocess.run(['xcrun', '--sdk', 'iphoneos', 'clang', '-target', 'arm64-apple-ios18.0',
                        '-isysroot', sdk, '-x', 'c', '-', '-o', str(binary)],
                       input=b'int main(void) { return 0; }\n', check=True)
        subprocess.run(['codesign', '--force', '--sign', '-', '--entitlements',
                        str(ROOT / 'app/Madeira/Madeira.entitlements'), str(app)], check=True)
        subprocess.run(['codesign', '--verify', '--strict', str(app)], check=True)
        entitlements = subprocess.check_output(['codesign', '-d', '--entitlements', ':-', str(app)])
        self.assertTrue(plistlib.loads(entitlements)['com.apple.security.cs.allow-jit'])
        with zipfile.ZipFile(self.root / 'probe.zip', 'w') as archive:
            archive.write(binary, 'Madeira')
            runtime.validate_app_executable(archive, '')

    def test_optional_payload_isolation(self):
        # Identical source tree, SDK and component manifests. Only the
        # application resources and the requested engine differ.
        self.snapshots()
        ipa = self.ipa()
        with zipfile.ZipFile(ipa) as z:
            app = {p: z.read(p) for p in z.namelist()}
        resources = [
            'Frameworks/ObeliskCore.framework/ObeliskCore',
            'Frameworks/ObeliskCore.framework/Info.plist',
            'Frameworks/DXMTNative.framework/DXMTNative',
            'Frameworks/DXMTNative.framework/Info.plist',
            'obelisk-guestfiles/runtime-id.txt',
            'obelisk-guestfiles/dash',
            'obelisk-guestfiles/wine/bin/wine',
            'obelisk-guestfiles/wine/bin/wineserver',
            'obelisk-guestfiles/wine/lib/wine/x86_64-unix/ntdll.so',
        ]

        def verify(files, private, allowed, empty=None):
            output = self.root / 'step-output'
            output.write_text('')
            env = {'MADEIRA_OBELISK_PAYLOAD': '/synthetic-input' if private else '',
                   'GITHUB_OUTPUT': str(output), 'MADEIRA_RUNTIME_SDK': self.sdk}
            with zipfile.ZipFile(ipa, 'w') as z:
                for name, data in app.items():
                    z.writestr(name, data)
                for name in files:
                    z.writestr('Payload/Madeira.app/' + name, b'' if name == empty or name.endswith('/') else b'fixture')
            with patch.dict(os.environ, env), patch.object(sys, 'argv', ['runtime-components.py', 'ipa', str(ipa)]):
                if allowed:
                    runtime.main()
                    self.assertEqual(output.read_text(), 'ipa_cacheable=false\n' if private else 'ipa_cacheable=true\n')
                else:
                    with self.assertRaisesRegex(ValueError, 'Obelisk'):
                        runtime.main()
                    self.assertEqual(output.read_text(), '')

        verify([], False, True)
        verify(resources, True, True)
        with self.subTest('generic build rejects a private archive'):
            verify(resources, False, False)
        with self.subTest('private build rejects a generic archive'):
            verify([], True, False)
        for missing in resources:
            with self.subTest(missing=missing):
                verify([p for p in resources if p != missing], True, False)
            with self.subTest(empty=missing):
                verify(resources, True, False, empty=missing)
        for leftover in resources + ['Frameworks/OBELISKCORE.framework/', 'Obelisk-GuestFiles/extra']:
            with self.subTest(leftover=leftover):
                verify([leftover], False, False)

    def test_package_completeness_source_and_corruption(self):
        self.snapshots()
        ipa = self.ipa()
        runtime.validate_ipa(ipa, self.sdk)
        with zipfile.ZipFile(ipa) as archive:
            original = {p: archive.read(p) for p in archive.namelist()}
        for missing in ['vcruntime140.dll', 'mfc140.dll', 'mfc140u.dll']:
            with zipfile.ZipFile(ipa, 'w') as archive:
                for filename, data in original.items():
                    if filename != 'Payload/Madeira.app/x86_64-vcruntime/' + missing:
                        archive.writestr(filename, data)
            with self.assertRaises(KeyError, msg=missing):
                runtime.validate_ipa(ipa, self.sdk)
        for name, entry in runtime.CONTRACT.items():
            for path in entry['required']:
                with zipfile.ZipFile(ipa, 'w') as archive:
                    for filename, data in original.items():
                        if filename != 'Payload/Madeira.app/' + path:
                            archive.writestr(filename, data)
                with self.assertRaises(KeyError, msg=path):
                    runtime.validate_ipa(ipa, self.sdk)
        with zipfile.ZipFile(ipa, 'w') as archive:
            for filename, data in original.items():
                archive.writestr(filename, data)
            archive.writestr('../escape', b'bad')
        with self.assertRaises(ValueError):
            runtime.validate_ipa(ipa, self.sdk)
        with zipfile.ZipFile(ipa, 'w') as archive:
            archive.writestr('Payload/Madeira.app/Madeira', b'incomplete old CI IPA')
        with self.assertRaises(KeyError):
            runtime.validate_ipa(ipa, self.sdk)

    def test_all_source_change_permutations(self):
        recipes = [('build/madeira-dock/build.sh', {'dock'}),
                   ('build/windows-runtime/build.sh', {'windows'}),
                   ('build/moltenvk-ios/build.sh', {'moltenvk', 'zink'}),
                   ('build/mesa-ios/build.sh', {'zink'}),
                   ('build/mesa-d3d12/build.sh', {'mesa-d3d12'}),
                   ('build/dxvk/build.sh', {'vulkan-pe'}),
                   ('build/mesa-ios/build-kosmickrisp.sh', {'kosmickrisp'})]
        keys = {n: runtime.input_key(n, self.sdk) for n in runtime.CONTRACT}
        contents = {p: (self.root / p).read_bytes() for p, _ in recipes}
        for selected in product([False, True], repeat=len(recipes)):
            changed = set()
            for enabled, (path, affected) in zip(selected, recipes):
                (self.root / path).write_bytes(contents[path] + (b' changed' if enabled else b''))
                if enabled:
                    changed |= affected
            actual = {n for n in keys if runtime.input_key(n, self.sdk) != keys[n]}
            self.assertEqual(changed, actual, selected)
        for path, data in contents.items():
            (self.root / path).write_bytes(data)
        self.write('tools/build/runtime-components.py', b'validation-only change')
        self.write('app/Madeira/Library.swift', b'app-only change')
        self.assertEqual(keys, {n: runtime.input_key(n, self.sdk) for n in keys})
        for name in keys:
            self.assertNotEqual(keys[name], runtime.input_key(name, 'different-sdk'))


if __name__ == '__main__':
    unittest.main()
