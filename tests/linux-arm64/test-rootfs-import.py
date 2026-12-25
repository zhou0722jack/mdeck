#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Offline importer tests using synthetic Linux directory and tar inputs."""
import io
import os
from pathlib import Path
import runpy
import stat
import struct
import tarfile
import tempfile
import unittest
from unittest.mock import patch

convert = runpy.run_path(str(Path(__file__).with_name("import-rootfs.py")))["convert"]


class RootfsImport(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.src = self.root / "input.tar"
        self.out = self.root / "guest.ngfs"

    def archive(self, *entries, compression=""):
        with tarfile.open(self.src, "w:" + compression) as tar:
            for name, kind, data in entries:
                h = tarfile.TarInfo(name)
                h.type = kind
                h.mode = 0o4755
                if kind in (tarfile.SYMTYPE, tarfile.LNKTYPE):
                    h.linkname = data
                elif kind == tarfile.REGTYPE:
                    h.size = len(data)
                tar.addfile(h, io.BytesIO(data) if h.size else None)

    def decode(self, src, omitted=0):
        count, size, skipped = convert(src, self.out)
        data = self.out.read_bytes()
        self.assertEqual((size, skipped), (len(data), omitted))
        self.assertEqual(data[:12], b"NGFS0001" + struct.pack("<I", count))
        entries = {}
        pos = 12
        for _ in range(count):
            n, mode, length = struct.unpack_from("<IIQ", data, pos)
            pos += 16
            path = data[pos:pos+n].decode()
            pos += n
            entries[path] = mode, data[pos:pos+length]
            pos += length
        self.assertEqual(len(entries), count)
        self.assertEqual(list(entries), sorted(entries))
        self.assertEqual(pos, len(data))
        return entries

    def test_distro_layouts(self):
        entries = [
            ("./", tarfile.DIRTYPE, b""),
            ("./bin", tarfile.SYMTYPE, "usr/bin"),
            ("./etc/os-release", tarfile.SYMTYPE, "../usr/lib/os-release"),
            ("usr/lib/os-release", tarfile.REGTYPE, b'ID=debian\n'),
            ("usr/bin/echo", tarfile.LNKTYPE, "./usr/bin/sh"),
            ("usr/bin/sh", tarfile.LNKTYPE, "usr/bin/busybox"),
            ("usr/bin/busybox", tarfile.REGTYPE, b"\x7fELF\x00!"),
            ("usr/bin", tarfile.DIRTYPE, b""),
            ("usr/bin/env", tarfile.SYMTYPE, "/bin/busybox"),
            ("dev/null", tarfile.CHRTYPE, b""),
        ]
        previous = None
        for i, comp in enumerate(("", "gz", "xz")):
            self.archive(*(entries if i % 2 else reversed(entries)), compression=comp)
            nodes = self.decode(self.src, omitted=1)
            self.assertNotIn("/", nodes)
            self.assertNotIn("/dev/null", nodes)
            self.assertEqual(nodes["/usr"], (stat.S_IFDIR | 0o755, b""))
            self.assertEqual(nodes["/usr/bin/echo"], (stat.S_IFREG | 0o755, b"\x7fELF\x00!"))
            self.assertEqual(nodes["/usr/bin/sh"], nodes["/usr/bin/busybox"])
            self.assertEqual(nodes["/bin"], (stat.S_IFLNK | 0o755, b"usr/bin"))
            self.assertEqual(nodes["/etc/os-release"][1], b"../usr/lib/os-release")
            self.assertEqual(nodes["/usr/bin/env"][1], b"/bin/busybox")
            if previous:
                self.assertEqual(previous, self.out.read_bytes())
            previous = self.out.read_bytes()
            self.out.unlink()

    def test_directory(self):
        root = self.root / "tree"
        (root / "etc").mkdir(parents=True)
        (root / "etc" / "文件").write_bytes(b"\x00\xff")
        (root / "etc" / "empty").touch()
        (root / "echo").write_bytes(b"\x7fELFtest")
        (root / "script").write_bytes(b"#!/bin/sh\n")
        nodes = self.decode(root)
        self.assertEqual(nodes["/echo"][1], b"\x7fELFtest")
        if os.name == "nt":
            for name in ["/echo", "/script"]:
                self.assertEqual(nodes[name][0] & 0o111, 0o111)
        self.assertEqual(nodes["/etc/文件"][1], b"\x00\xff")
        self.assertEqual(nodes["/etc/empty"][1], b"")
        with self.assertRaises(FileExistsError):
            convert(root, self.out)

    def test_no_host_link_follow(self):
        root = self.root / "tree"
        root.mkdir()
        (self.root / "outside").write_bytes(b"outside")
        try:
            os.symlink("../outside", root / "link")
        except OSError:
            self.skipTest("symlink creation disabled")
        nodes = self.decode(root)
        self.assertTrue(stat.S_ISLNK(nodes["/link"][0]))
        self.assertEqual(nodes["/link"][1], b"../outside")

    def test_invalid_inputs(self):
        reg, hard, sym = tarfile.REGTYPE, tarfile.LNKTYPE, tarfile.SYMTYPE
        cases = [[(name, reg, b"bad")] for name in
                 ("../outside", "a/../b", "/absolute", "C:/drive", "a\\b", "z"*256)]
        cases.extend([
            [("a", hard, "../outside")],
            [("a", hard, "b")],
            [("a", hard, "b"), ("b", hard, "a")],
            [("a", reg, b"A"), ("./a", reg, b"B")],
            [("a", sym, "/b"), ("a/x", reg, b"bad")],
            [("a/x", reg, b"bad"), ("a", sym, "/b")],
            [("a", sym, "")],
            [("a", sym, "x\\y")],
            [("a", sym, "z"*256)],
        ])
        for entries in cases:
            with self.subTest(entries=entries):
                self.archive(*entries)
                with self.assertRaises(ValueError):
                    convert(self.src, self.out)
                self.assertFalse(self.out.exists())

    def test_size_limits(self):
        self.archive(("a", tarfile.REGTYPE, b"12345"), ("b", tarfile.LNKTYPE, "a"))
        for name, limit in [("MAX_FILE", 4), ("MAX_ENTRIES", 1), ("MAX_IMAGE", 55)]:
            with self.subTest(name=name), patch.dict(convert.__globals__, {name: limit}):
                with self.assertRaises(ValueError):
                    convert(self.src, self.out)
                self.assertFalse(self.out.exists())


if __name__ == "__main__":
    unittest.main()
