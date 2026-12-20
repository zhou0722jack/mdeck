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


if __name__ == '__main__':
    unittest.main()
