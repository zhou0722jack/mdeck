#!/usr/bin/env python3
"""Verify the optional local graphics payload from Madeira 0.2.216 public-id."""
import argparse
import hashlib
import os
from pathlib import Path
import runpy
import stat
import subprocess
import zipfile

ENV = 'MADEIRA_GRAPHICS_216_IPA'
PREFIX = 'Payload/Madeira.app/'
# Source member -> (staged path, byte count, SHA-256 before local re-signing).
# Keep the older Mesa licence separate from the current source build's notice.
FILES = {
    'd3d12/libmetalirconverter-4.0.3.dylib': (
        'd3d12/libmetalirconverter-4.0.3.dylib', 30171232,
        '0e4528ae251161d9280ead07e1baf4ba0722564b313523e8abb9eacad644db34'),
    'd3d12/APPLE-MSC-LICENSE.rtf': (
        'd3d12/APPLE-MSC-LICENSE.rtf', 77453,
        '20108dfe30663a2c6c717d9c5ca92486d9a4682c85c8ab344b20470feac8d0c3'),
    'gl/libvulkan_kosmickrisp-26.2.4.dylib': (
        'gl/libvulkan_kosmickrisp-26.2.4.dylib', 13805296,
        '24d97179ef0ad2838b811fb34841ea8f29d5f1c058e3b7958112cb1d94d312ce'),
    'licenses/KosmicKrisp-Mesa-license.rst': (
        'licenses/KosmicKrisp-Mesa-26.2.4-license.rst', 1816,
        '0d1a0472ecc81830e75c20d59b0ea02841e3db21255e0ebad97ab682c54d6615'),
}


def digest(data):
    return hashlib.sha256(data).hexdigest()


def verified_payload(ipa, check_binary):
    payload = {}
    with zipfile.ZipFile(ipa) as archive:
        for source, (dest, size, sha) in FILES.items():
            entries = [e for e in archive.infolist() if e.filename.casefold() == (PREFIX + source).casefold()]
            if len(entries) != 1 or entries[0].filename != PREFIX + source:
                raise ValueError(f'missing or ambiguous graphics member: {source}')
            info = entries[0]
            if stat.S_IFMT(info.external_attr >> 16) not in (0, stat.S_IFREG) or info.file_size != size:
                raise ValueError(f'invalid graphics member: {source}')
            data = archive.read(info)
            if digest(data) != sha:
                raise ValueError(f'graphics checksum mismatch: {source}')
            if dest.endswith('.dylib'):
                check_binary(dest, data)
            payload[dest] = data
    return payload


def stage(bundle, check_binary):
    # Runs after Xcode, only in the final product. No source farm or cache writes.
    for dest, _, _ in FILES.values():
        target = bundle / dest
        if target.parent.is_symlink() or target.is_symlink() or target.exists():
            raise ValueError(f'unexpected existing graphics resource: {dest}')
    if not os.environ.get(ENV):
        return {}
    if bundle.suffix != '.app' or bundle.is_symlink() or not bundle.is_dir():
        raise ValueError('expected a built app directory')
    result = {}
    for dest, data in verified_payload(os.environ[ENV], check_binary).items():
        target = bundle / dest
        target.parent.mkdir(parents=True, exist_ok=True)
        with target.open('xb') as output:
            output.write(data)
        if dest.endswith('.dylib'):
            target.chmod(0o755)
            subprocess.run(['codesign', '--force', '--sign', '-', '--timestamp=none', target], check=True)
            subprocess.run(['codesign', '--verify', '--strict', target], check=True)
            data = target.read_bytes()
            check_binary(dest, data)
        result[dest] = digest(data)
    return result


def validate(archive, manifest, check_binary):
    expected = {PREFIX + dest for dest, _, _ in FILES.values()}
    folded = {s.casefold() for s in expected}
    present = {p for p in archive.namelist() if p.casefold() in folded}
    if not os.environ.get(ENV):
        if manifest or present:
            raise ValueError('unexpected optional graphics in universal IPA')
        return True
    if present != expected or set(manifest) != {p.removeprefix(PREFIX) for p in expected}:
        raise ValueError('incomplete optional graphics in IPA')
    for dest, size, sha in FILES.values():
        if archive.getinfo(PREFIX + dest).file_size > size + 1024 * 1024:
            raise ValueError(f'oversize graphics member: {dest}')
        data = archive.read(PREFIX + dest)
        if digest(data) != manifest[dest] or (not dest.endswith('.dylib') and digest(data) != sha):
            raise ValueError(f'packaged graphics checksum mismatch: {dest}')
        if dest.endswith('.dylib'):
            check_binary(dest, data)
    return False  # local payloads must never seed universal package caches


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('action', choices=['verify'])
    parser.add_argument('ipa', type=Path)
    args = parser.parse_args()
    runtime = runpy.run_path(str(Path(__file__).with_name('runtime-components.py')))
    try:
        for dest in verified_payload(args.ipa, runtime['check_binary']):
            print('Verified', dest)
    except (OSError, ValueError, zipfile.BadZipFile) as error:
        parser.error(str(error))
