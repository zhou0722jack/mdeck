#!/usr/bin/env python3
"""Exercise the patched production mutex with an unreadable parent frame."""
import os
from pathlib import Path
import platform
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[2]
HEADER = 'FEXCore/include/FEXCore/Utils/WritePriorityMutex.h'
PATCHES = sorted((ROOT / 'build/fex-patches').glob('*.patch'))


def run(*args, **kwargs):
    return subprocess.run(list(map(str, args)), check=True, **kwargs)


assert platform.system() == 'Darwin' and platform.machine() == 'arm64', 'Requires an ARM64 Mac'
with tempfile.TemporaryDirectory(prefix='mdeck-fex-lock-') as temporary:
    work = Path(temporary)
    tree = work / 'source'
    tree.mkdir()
    run('git', 'init', '-q', tree)
    names = set(re.findall(r'^--- a/([^\t\r\n]+)', ''.join(p.read_text() for p in PATCHES), re.M))
    for name in names:
        path = tree / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(subprocess.check_output(['git', '-C', str(ROOT / 'FEX'), 'show', 'HEAD:' + name]))
    for patch in PATCHES:
        run('git', '-C', tree, 'apply', patch)
    fixed = (tree / HEADER).read_text()
    original = subprocess.check_output(['git', '-C', str(ROOT / 'FEX'), 'show', 'HEAD:' + HEADER], text=True)
    fixture = (ROOT / 'tests/host/fixtures/FEXLockDiagnosticCheck.cpp').read_text()
    for label, header in [('fixed', fixed), ('original', original)]:
        mutex = header[header.index('class Mutex final {'):header.index('/* iOS-Madeira ml455')]
        # Keep the entire production mutex, substituting only the platform TEB
        # register. A Mac thread has no Wine TEB at x18.
        assert mutex.count('__asm volatile("mov %0, x18" : "=r"(Teb));') == 2
        mutex = mutex.replace('__asm volatile("mov %0, x18" : "=r"(Teb));', 'Teb = FixtureTeb;')
        mutex = mutex.replace('private:', 'public:')  # Observe the actual owner diagnostic slots.
        source = work / (label + '.cpp')
        source.write_text('#define EXPECT_FIXED ' + str(int(label == 'fixed')) + '\n' + fixture.replace('@MUTEX@', mutex))
        binary = work / label
        run('xcrun', '--sdk', 'macosx', 'clang++', '-std=c++20', '-O1', '-g',
            '-fno-omit-frame-pointer', '-fno-optimize-sibling-calls', '-fsanitize=address,undefined',
            '-I', ROOT / 'FEX/FEXCore/include', source, '-o', binary)
        env = dict(os.environ, ASAN_OPTIONS='detect_leaks=0:detect_stack_use_after_return=0')
        env.pop('MADEIRA_FEX_LOCK_READ_RING', None)
        result = subprocess.run([str(binary)], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=60)
        if label == 'fixed':
            assert result.returncode == 0, result.stdout + result.stderr
            assert 'PASS lean shared path' in result.stdout, result.stdout
            print(result.stdout.strip())
            ring = subprocess.run([str(binary)], env=dict(env, MADEIRA_FEX_LOCK_READ_RING='1'), stdout=subprocess.PIPE,
                                  stderr=subprocess.PIPE, text=True, timeout=60)
            assert ring.returncode == 0, ring.stdout + ring.stderr
            assert 'PASS opt-in read-holder ring' in ring.stdout, ring.stdout
            print(ring.stdout.strip())
        else:
            assert result.returncode != 0, 'Original unsafe frame walk unexpectedly survived'
            assert 'SEGV' in result.stderr or result.returncode < 0, result.stderr
            print('PASS original production frame walk faults on the same guarded stack')
print('PASS complete FEX patch chain, real production mutex and guarded ARM64 frame regression')
