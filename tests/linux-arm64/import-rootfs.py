#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Convert a trusted, quiescent Linux tree or tar[.gz/.xz] into a read-only NGFS0001 image.

Run: python3 import-rootfs.py SOURCE OUTPUT
Tar preserves Linux permissions and links on Windows. Prefer it to unpacked
directories, which use host-reported permission bits plus execute bits for
ELF and #! files on Windows. The image stores files,
directories and symlinks only. Hard links become independent copies. Ownership,
times, extended attributes, special permission bits and device nodes are omitted.
The converter stages bytes in an anonymous temporary stream, never extracts paths,
and never resolves symlink targets against the host. It needs scratch disk space
up to the size of the imported regular files.
"""
import argparse
import io
import os
from pathlib import Path
import stat
import struct
import tarfile
from tempfile import TemporaryFile


MAX_ENTRIES = 100_000
MAX_IMAGE = 512 << 20
MAX_FILE = 128 << 20
HEADER = struct.Struct("<8sI")
RECORD = struct.Struct("<IIQ")


def guest_path(name):
    if name.startswith("/") or "\\" in name or "\0" in name:
        raise ValueError(f"invalid archive path {name!r}")
    parts = [p for p in name.encode("utf-8").split(b"/") if p not in (b"", b".")]
    if any(p == b".." or len(p) > 255 for p in parts) or (parts and parts[0][1:2] == b":"):
        raise ValueError(f"invalid path component in {name!r}")
    path = b"/" + b"/".join(parts)
    if len(path) > 4095:
        raise ValueError("path exceeds 4095 bytes")
    return path


def transfer(src, dst, size):
    while size:
        chunk = src.read(min(size, 1 << 20))
        if not chunk:
            raise ValueError("truncated file")
        dst.write(chunk)
        size -= len(chunk)


class Image:
    def __init__(self, spool):
        self.spool = spool
        self.entries = {}
        self.implicit = set()
        self.links = {}
        self.size = HEADER.size
        self.omitted = 0

    def add(self, path, mode, size=0, source=None):
        if path == b"/":
            if not stat.S_ISDIR(mode):
                raise ValueError("the root must be a directory")
            return
        if path in self.entries:
            if path in self.implicit and stat.S_ISDIR(mode):
                self.implicit.remove(path)
                self.entries[path] = (mode, 0, 0)
                return
            raise ValueError(f"duplicate or conflicting path {path!r}")
        if size < 0 or size > MAX_FILE:
            raise ValueError(f"invalid file size {size}")
        if len(self.entries) >= MAX_ENTRIES:
            raise ValueError("too many entries")
        self.size += RECORD.size + len(path) + size
        if self.size > MAX_IMAGE:
            raise ValueError("image exceeds size limit")
        self.entries[path] = (mode, self.spool.tell(), size)
        if size:
            transfer(source, self.spool, size)

    def prepare(self, name):
        path = guest_path(name)
        parent = path.rpartition(b"/")[0]
        while parent:
            if parent in self.entries:
                if not stat.S_ISDIR(self.entries[parent][0]):
                    raise ValueError(f"non-directory parent {parent!r}")
                break
            self.add(parent, stat.S_IFDIR | 0o755)
            self.implicit.add(parent)
            parent = parent.rpartition(b"/")[0]
        return path

    def symlink(self, path, mode, target):
        data = target.encode("utf-8")
        if (not data or len(data) > 4095 or b"\0" in data or b"\\" in data or
                any(len(component) > 255 for component in data.split(b"/"))):
            raise ValueError(f"invalid symlink target for {path!r}")
        self.add(path, stat.S_IFLNK | mode, len(data), io.BytesIO(data))

    def archive(self, src):
        with tarfile.open(src, "r|*") as tar:
            for member in tar:
                path = self.prepare(member.name)
                mode = member.mode & 0o777
                if member.isdir():
                    self.add(path, stat.S_IFDIR | mode)
                elif member.isfile():
                    with tar.extractfile(member) as stream:
                        self.add(path, stat.S_IFREG | mode, member.size, stream)
                elif member.issym():
                    self.symlink(path, mode, member.linkname)
                elif member.islnk():
                    self.add(path, stat.S_IFREG | mode)
                    self.links[path] = guest_path(member.linkname)
                else:
                    self.omitted += 1
        # Archive hard links use root-relative names, including forward references.
        for key in list(self.links):
            if key not in self.links:
                continue
            chain = set()
            while key in self.links:
                if key in chain:
                    raise ValueError("hard link cycle")
                chain.add(key)
                key = self.links[key]
            if key not in self.entries or not stat.S_ISREG(self.entries[key][0]):
                raise ValueError(f"missing regular file for hard link: {key!r}")
            self.size += len(chain) * self.entries[key][2]
            if self.size > MAX_IMAGE:
                raise ValueError("expanded hard links exceed image size limit")
            for alias in chain:
                self.entries[alias] = self.entries[key]
                del self.links[alias]

    def directory(self, root):
        pending = [root]
        while pending:
            with os.scandir(pending.pop()) as entries:
                for item in entries:
                    file = Path(item.path)
                    path = self.prepare(file.relative_to(root).as_posix())
                    info = item.stat(follow_symlinks=False)
                    mode = info.st_mode & 0o777
                    if stat.S_ISLNK(info.st_mode):
                        target = os.readlink(file)
                        if os.name == "nt":
                            if os.path.splitdrive(target)[0]:
                                raise ValueError("use a tar for Windows drive-qualified symlinks")
                            target = target.replace("\\", "/")
                        self.symlink(path, mode, target)
                    elif is_reparse_point(info):
                        raise ValueError(f"unsupported reparse point {file}")
                    elif stat.S_ISDIR(info.st_mode):
                        self.add(path, stat.S_IFDIR | mode)
                        pending.append(file)
                    elif stat.S_ISREG(info.st_mode):
                        with file.open("rb") as stream:
                            if os.name == "nt" and stream.peek(4).startswith((b"\x7fELF", b"#!")):
                                mode |= 0o111
                            self.add(path, stat.S_IFREG | mode, info.st_size, stream)
                    else:
                        self.omitted += 1

    def write(self, output):
        with output.open("xb") as out:
            out.write(HEADER.pack(b"NGFS0001", len(self.entries)))
            for path, (mode, offset, size) in sorted(self.entries.items()):
                out.write(RECORD.pack(len(path), mode, size))
                out.write(path)
                if size:
                    self.spool.seek(offset)
                    transfer(self.spool, out, size)


def is_reparse_point(info):
    return getattr(info, "st_file_attributes", 0) & getattr(stat, "FILE_ATTRIBUTE_REPARSE_POINT", 0)


def convert(src, output):
    info = src.lstat()
    if stat.S_ISLNK(info.st_mode) or is_reparse_point(info):
        raise ValueError("source path must not be a link")
    with TemporaryFile() as spool:
        image = Image(spool)
        if stat.S_ISDIR(info.st_mode):
            image.directory(src)
        elif stat.S_ISREG(info.st_mode):
            image.archive(src)
        else:
            raise ValueError("expected directory or tar archive")
        image.write(output)
        return len(image.entries), image.size, image.omitted


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("source", type=Path)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    try:
        count, size, skipped = convert(args.source, args.output)
    except (OSError, ValueError, tarfile.TarError) as exc:
        parser.error(str(exc))
    print(f"NGFS0001: {count} entries, {size} bytes, {skipped} special files omitted")


if __name__ == "__main__":
    main()
