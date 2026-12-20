#!/usr/bin/env python3
"""Select the versioned Wine PE farm from the pinned source, preserving owners."""
from pathlib import Path
import re
import os
import importlib.util
import json
import shutil
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[2]
DXMT = {'d3d9.dll', 'd3d9shim.dll', 'd3d9-emulated.dll', 'd3d10core.dll',
        'd3d11.dll', 'dxgi.dll', 'winemetal.dll', 'nvapi64.dll'}
CUSTOM = {'faultrep.dll', 'madeira_d3d12.dll', 'xtajit64.dll', 'xtajit.dll',
          'dockhost.exe', 'dock-notices.txt', 'sdl3.dll', 'sdl3-notices.txt', 'wineconsole.exe', 'chcp.com', 'wineios.drv', 'tftrace-x64.dll'}


def targets(arch, names=None, *, extended=False):
    modules = {}
    for category in ('dlls', 'programs'):
        for makefile in (ROOT / 'wine' / category).glob('*/Makefile.in'):
            match = re.search(r'^MODULE\s*=\s*(\S+)', makefile.read_text(), re.M)
            if match:
                modules[match[1].lower()] = (makefile.parent.name, category, match[1])
    result = []
    farm = ROOT / f'app/Madeira/{arch}-windows'
    contract = json.loads((ROOT / 'tools/build/runtime-components.json').read_text())['windows']
    prebuilt = set(contract['prebuilt'])
    if names is None:
        required = contract['required']
        names = {p.name for p in farm.iterdir() if p.is_file()} | {
            Path(p).name for p in required if p.startswith(f'{arch}-windows/')}
    for dest in sorted(farm / name for name in names):
        # Wine 11.22 removed the non-i386 exports from these legacy DLLs.
        # Keep the versioned compatibility files, never rebuild x86 thiscall
        # specs as ARM64EC or silently drop an import from the farm.
        if f'{arch}-windows/{dest.name}' in prebuilt:
            if not dest.is_file() or dest.is_symlink():
                raise ValueError(f'Missing versioned Wine input: {dest.name}')
            continue
        name = dest.name.lower()
        dxmt = DXMT if arch == 'arm64ec' else {'d3d9.dll', 'd3d11.dll', 'dxgi.dll', 'winemetal.dll'}
        if name.endswith('-optin.dll') and name != 'dbgcore-optin.dll':
            continue  # built in isolation by build-optin-dlls.sh
        if not extended and (name in dxmt | CUSTOM or (arch == 'arm64ec' and name in {'d3d12.dll', 'd3d12core.dll'})):
            continue
        # farm files installed under another name than their Wine module's (build-modules.sh)
        source = {'d3d9-wined3d.dll': 'd3d9.dll', 'dbgcore-optin.dll': 'dbgcore.dll'}.get(name, name)
        if source not in modules:
            if dest.suffix.lower() in {'.exe', '.tlb'} or name.startswith('.'):
                continue  # versioned test programs and type libraries
            raise ValueError(f'No source owner for {dest.relative_to(ROOT)}')
        directory, category, module = modules[source]
        result.append((f'{category}/{directory}/{arch}-windows/{module}', dest.name, directory))
    if not result:
        raise ValueError(f'No Wine targets selected for {arch}')
    return result


def install(arch, selected):
    build = ROOT / 'wine/build-macos'
    subprocess.run(['make', '-C', str(build), '-j' + os.environ.get('JOBS', '8'),
                    *(target for target, _, _ in selected)], check=True)
    strip = ROOT / 'toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin/aarch64-w64-mingw32-strip'
    for target, name, _ in selected:
        dest = ROOT / f'app/Madeira/{arch}-windows' / name
        shutil.copyfile(build / target, str(dest) + '.tmp')
        if dest.suffix != '.tlb':
            subprocess.run([str(strip), '--strip-debug', str(dest) + '.tmp'], check=True)
        Path(str(dest) + '.tmp').replace(dest)


def extended_targets():
    spec = json.loads((ROOT / 'tools/build/runtime-components.json').read_text())['windows']
    optional = set(spec['extra_modules'])
    console = {'wineconsole.exe', 'chcp.com'}
    if len(optional) != len(spec['extra_modules']) or any(
            not re.fullmatch(r'[a-zA-Z0-9_.+-]+\.(dll|exe)', name) for name in optional):
        raise ValueError('invalid extra module inventory')
    selected = targets('arm64ec', optional | console, extended=True)
    if {name for _, name, _ in selected} != optional | console:
        raise ValueError('extra Wine modules include a non-Wine target')
    return spec, optional, console, selected


def verify_extended_targets():
    _, _, _, selected = extended_targets()
    makefile = (ROOT / 'wine/build-arm64ec/Makefile').read_text()
    rules = set(re.findall(r'^(?:dlls|programs)/[^/]+/arm64ec-windows/[^/ :\n]+(?=[ :])', makefile, re.M))
    missing = sorted(target for target, _, _ in selected if target not in rules)
    if missing:
        raise ValueError(f'Wine configure omitted {len(missing)} optional PE targets: {missing}')
    print(f'PASS: all {len(selected)} additional ARM64EC targets exist in the configured Makefile')


def install_extended():
    """Build optional programs and DLLs straight into the hidden farm, never system32."""
    spec, optional, console, selected = extended_targets()
    bundle = ROOT / 'app/Madeira'
    farm = bundle / 'arm64ec-windows'
    extra = farm / 'extra-modules/arm64ec-windows'
    extra.mkdir(parents=True, exist_ok=True)
    build = ROOT / 'wine/build-arm64ec'
    strip = ROOT / 'toolchains/llvm-mingw-20260421-ucrt-macos-universal/bin/arm64ec-w64-mingw32-strip'
    subprocess.run(['make', '-C', str(build), '-j' + os.environ.get('JOBS', '8'),
                    *(target for target, _, _ in selected)], check=True)
    for target, name, _ in selected:
        dest = (farm if name in console else extra) / name
        if name in optional and (farm / name).exists():
            raise ValueError('extra module would shadow a default module: ' + name)
        temp = dest.with_suffix(dest.suffix + '.tmp')
        subprocess.run([str(strip), '--strip-debug', '-o', str(temp), str(build / target)], check=True)
        temp.replace(dest)
    for path in spec['required']:
        if path.startswith('nls/extra/'):
            dest = bundle / path
            dest.parent.mkdir(parents=True, exist_ok=True)
            shutil.copyfile(ROOT / 'wine/nls' / dest.name, dest)
    print(f'Installed {len(optional)} optional Wine modules, console programs and extra code pages')


def close_imports():
    spec = importlib.util.spec_from_file_location('runtime', ROOT / 'tools/build/runtime-components.py')
    runtime = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(runtime)
    for arch in ['arm64ec', 'aarch64']:
        farm = ROOT / f'app/Madeira/{arch}-windows'
        for _ in range(16):
            files = {p.name.lower(): p.read_bytes() for p in farm.iterdir() if p.is_file()}
            missing = runtime.missing_imports(files)
            if not missing:
                break
            selected = targets(arch, missing)
            if len(selected) != len(missing):
                raise ValueError(f'{arch}: missing a DLL owned by DXMT/FEX/custom runtime: {missing}')
            print(f'{arch}: building imported modules: {sorted(missing)}', flush=True)
            if arch == 'arm64ec':
                subprocess.run([str(ROOT / 'build/wine-pe/build-modules.sh'),
                                *(directory for _, _, directory in selected)], check=True)
            else:
                install(arch, selected)
        else:
            raise ValueError(f'{arch}: import closure did not converge')


def main():
    if sys.argv[1:] == ['check-extended']:
        verify_extended_targets()
        return
    if sys.argv[1:] == ['extended']:
        install_extended()
        return
    if sys.argv[1:] == ['closure']:
        close_imports()
        return
    arch, action = sys.argv[1:]
    selected = targets(arch)
    if action == 'list':
        print('\n'.join(directory if name != 'd3d9-wined3d.dll' else 'd3d9-wined3d'
                        for _, name, directory in selected))
    else:
        install(arch, selected)


if __name__ == '__main__':
    try:
        main()
    except subprocess.CalledProcessError as error:
        raise SystemExit(error.returncode)
