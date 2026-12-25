#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright 2026 Madeira contributors
# Madeira Converter Exception: see LICENSE-EXCEPTION.md
"""Runs GOGSetup's tests (tests/host/gog-setup) and Playport's Galaxy service tests (tests/host/gog-galaxy) against the app's copy
in app/Madeira/SwiftGOG/Galaxy, as a temporary Swift package. Needs `swift`; without
it the check is skipped (exit 0) unless --require-swift. On memory-constrained Linux
hosts use --serial-xctest to compile the same tests directly without the SwiftPM service."""
from pathlib import Path
import shutil
import re
import subprocess
import sys
import tempfile

root = Path(__file__).resolve().parents[2]
if shutil.which('swift') is None:
    print('check-gog-galaxy: swift unavailable; skipped')
    sys.exit(1 if '--require-swift' in sys.argv else 0)
serial = '--serial-xctest' in sys.argv and sys.platform == 'linux'
with tempfile.TemporaryDirectory() as tmp:
    exe = Path(tmp) / 'gog-setup'
    r = subprocess.run(['swiftc', '-j1', *(['-static-stdlib'] if sys.platform != 'darwin' and not serial else []), str(root / 'tests/host/gog-setup/Stubs.swift'),
                        str(root / 'app/Madeira/SwiftGOG/GOGSetup.swift'), str(root / 'app/Madeira/Localization.swift'), str(root / 'tests/host/gog-setup/main.swift'),
                        '-o', str(exe)], capture_output=True, text=True)
    run = subprocess.run([str(exe)], capture_output=True, text=True) if r.returncode == 0 else None
    if run is None or 'ALL OK' not in run.stdout:
        print(r.stderr[-2000:] + (run.stdout[-2000:] + run.stderr[-2000:] if run else ''))
        print('check-gog-galaxy: FAIL (GOGSetup)')
        sys.exit(1)
    print('GOGSetup: ok')
with tempfile.TemporaryDirectory() as tmp:
    pkg = Path(tmp)
    (pkg / 'Sources/G').mkdir(parents=True)
    (pkg / 'Tests/GTests').mkdir(parents=True)
    for f in (root / 'app/Madeira/SwiftGOG/Galaxy').glob('*.swift'):
        shutil.copy(f, pkg / 'Sources/G' / f.name)
    shutil.copy(root / 'app/Madeira/Localization.swift', pkg / 'Sources/G/Localization.swift')
    shutil.copy(root / 'tests/host/gog-galaxy/Stub.swift', pkg / 'Sources/G/Stub.swift')
    shutil.copy(root / 'tests/host/gog-galaxy/GalaxyTests.swift', pkg / 'Tests/GTests/GalaxyTests.swift')
    (pkg / 'Package.swift').write_text('// swift-tools-version:5.9\nimport PackageDescription\n'
                                       'let package = Package(name: "G", targets: [.target(name: "G"), '
                                       '.testTarget(name: "GTests", dependencies: ["G"])])\n')
    if serial:
        # Linux XCTest normally generates this manifest during SwiftPM discovery.
        # Refuse a new signature we cannot register, never silently omit a case.
        test = pkg / 'Tests/GTests/GalaxyTests.swift'
        source = test.read_text()
        methods = re.findall(r'^    func (test\w+)\(\)([^{}]*)', source, re.M)
        assert len(methods) >= 14 and len(methods) == len(re.findall(r'\bfunc test\w+\(', source))
        entries = []
        for name, signature in methods:
            ref = 'GalaxyTests.' + name
            if 'async' in signature:
                ref = 'asyncTest(' + ref + ')'
            entries.append(f'("{name}", {ref})')
        main = pkg / 'main.swift'
        main.write_text('import XCTest\nXCTMain([testCase([' + ',\n'.join(entries) + '])])\n')
        subprocess.run(['swiftc', '-j1', '-parse-as-library', '-enable-testing', '-emit-module', '-module-name', 'G',
                        '-emit-library', *sorted((pkg / 'Sources/G').glob('*.swift')), '-o', pkg / 'libG.so'],
                       cwd=pkg, check=True)
        subprocess.run(['swiftc', '-j1', '-I', pkg, '-L', pkg, '-lG', '-Xlinker', '-rpath', '-Xlinker', pkg, test,
                        main, '-o', pkg / 'tests'], cwd=pkg, check=True)
        r = subprocess.run([pkg / 'tests'], cwd=pkg, capture_output=True, text=True)
        assert f'Executed {len(entries)} tests' in r.stdout + r.stderr
    else:
        r = subprocess.run(['swift', 'test', '--jobs', '1'], cwd=pkg, capture_output=True, text=True)
    out = r.stdout + r.stderr
    print('\n'.join(l for l in out.splitlines() if 'error' in l or 'Executed' in l or 'failed' in l))
    print('check-gog-galaxy: ' + ('ok' if r.returncode == 0 else 'FAIL'))
    sys.exit(r.returncode)
