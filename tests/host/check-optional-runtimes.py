#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Exercise 216 runtime selectors with local fixtures only. No redistributable downloads."""
from pathlib import Path
import json
import os
import re
import shlex
import sys
import struct
import subprocess
import tempfile

root = Path(__file__).resolve().parents[2]
app = root / "app/Madeira"
bridge = (app / "WineProcessBridge.m").read_text(encoding="utf-8")
runtime = (app / "VCRedist.swift").read_text(encoding="utf-8")
mono = (app / "WineMono.swift").read_text(encoding="utf-8")
launch = (app / "ContentView.swift").read_text(encoding="utf-8")
bcd = (app / "LibraryBCD.swift").read_text(encoding="utf-8")
project = (root / "app/Madeira.xcodeproj/project.pbxproj").read_text(encoding="utf-8")


def part(text, start, end):
    pos = text.index(start)
    return text[pos:text.index(end, pos)]


def native(tmp):
    c = r"""
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <strings.h>
#include <dirent.h>
""" + part(bridge, "static int madeira_d3dc47_usable(", "/* (d3dcompiler-47) END") + part(
        bridge, "static int madeira_bi_names(", "/* bepinex-auto end") + r"""
int main(int argc, char **argv) {
    if (argc == 3) {
        printf("%d", madeira_d3dc47_usable(argv[1], (unsigned short)strtoul(argv[2], NULL, 0)));
        return 0;
    }
    char out[256], found[128];
    int n = madeira_bepinex_scan(".", argc == 2 ? argv[1] : NULL, out, sizeof out, found, sizeof found);
    printf("%d:%s:%s", n, found, out);
    return 0;
}
"""
    cc = shlex.split(os.environ.get("CC", "cc"))
    exe = tmp / ("check.exe" if os.name == "nt" else "check")
    src = tmp / "main.c"
    src.write_text(c, encoding="utf-8")
    subprocess.run([*cc, "-std=gnu11", "-Wall", "-Wextra", "-Werror", str(src), "-o", str(exe)], check=True)

    def run(*args):
        return subprocess.check_output([str(exe), *args], cwd=tmp, text=True)

    (tmp / "Version.DLL").touch()
    assert run() == "0::"
    (tmp / "BePiNeX").mkdir()
    assert run() == "1:version:version=n,b"
    (tmp / "winmm.dll").touch()
    assert run("version,other=b") == "1:version winmm:version,other=b;winmm=n,b"
    (tmp / "winhttp.dll").touch()
    assert run() == "1:winhttp:winhttp=n,b"
    assert run("winhttp2=b") == "1:winhttp:winhttp2=b;winhttp=n,b"
    for custom in ("WINHTTP.DLL=d", "*winhttp=b", "a=b; WinHTTP =n", "abc,winhttp="):
        assert run(custom) == "0:winhttp:" + custom
    (tmp / "MelonLoader").mkdir()
    assert run() == "0::"
    (tmp / "MelonLoader").rmdir()
    (tmp / "BePiNeX").rmdir()
    (tmp / "doorstop_config.ini").touch()
    assert run() == "1:winhttp:winhttp=n,b"
    for machine in (0x8664, 0x14C):
        buf = bytearray(1 << 20)
        buf[:2] = b"MZ"
        struct.pack_into("<I", buf, 0x3C, 128)
        struct.pack_into("<4sH", buf, 128, b"PE\0\0", machine)
        pe = tmp / "compiler.dll"
        pe.write_bytes(buf)
        assert run(pe.name, str(machine)) == "1"
        assert run(pe.name, "0xaa64") == "0"
        for tag in (b"Wine placeholder DLL", b"Wine builtin DLL"):
            buf[64:64 + len(tag)] = tag
            pe.write_bytes(buf)
            assert run(pe.name, str(machine)) == "0"
        pe.write_bytes(buf[:64])
        assert run(pe.name, str(machine)) == "0"
    print("PASS native BepInEx override precedence and x64/x86 D3DCompiler selection")


def fonts():
    # Check the actual OpenType name records, including the derivative's copyright
    # and OFL license. A Windows filename alone is insufficient.
    families = {"arial": ("Arial", "Red Hat"), "times": ("Times New Roman", "Red Hat"),
                "cour": ("Courier New", "Red Hat"), "georgia": ("Georgia", "Gelasio"),
                "seg": ("Segoe UI", "Microsoft Corporation")}
    for folder, count in (("fonts-arial", 2), ("fonts-core", 19)):
        assert project.count(folder + " in Resources") == 2
        files = list((app / folder).glob("*.ttf"))
        assert len(files) == count
        licenses = "\n".join(f.read_text(encoding="utf-8") for f in (app / folder).glob("LICENSE*"))
        for file in files:
            assert '@"' + file.stem + '"' in bridge
            buf = file.read_bytes()
            num = struct.unpack_from(">H", buf, 4)[0]
            offset = next(struct.unpack_from(">I", buf, pos + 8)[0] for pos in range(12, 12 + 16 * num, 16)
                          if buf[pos:pos + 4] == b"name")
            _, records, start = struct.unpack_from(">HHH", buf, offset)
            names = {}
            for i in range(records):
                platform, _, _, key, length, pos = struct.unpack_from(">HHHHHH", buf, offset + 6 + i * 12)
                if key in (0, 1, 13) and platform == 3:
                    begin = offset + start + pos
                    names[key] = buf[begin:begin + length].decode("utf-16-be")
            family, author = next(value for key, value in families.items() if file.name.startswith(key))
            assert author in names[0] and author in licenses and names[1].startswith(family), file
            assert "SIL Open Font License" in names[13] and "1.1" in names[13]
    assert 'env.MADEIRA_ARIAL_FONT = 1' in (app / 'GameRecommendations.swift').read_text(encoding="utf-8")
    assert 'madeira_windows_fonts_prefix(prefix,' in bridge
    print("PASS exact family names, OFL notices and copyright records for 21 fonts")


def apple_prefix(tmp):
    if sys.platform != "darwin":
        print("SKIP Foundation prefix fixture (requires macOS)")
        return
    # Link the production implementations against Foundation and temporary test directories.
    src = r"""
#import <Foundation/Foundation.h>
#import <CommonCrypto/CommonDigest.h>
#include <assert.h>
#include <dirent.h>
#include <unistd.h>
#define ws_log(...) ((void)0)
#define MADEIRA_IMAGE_FILE_MACHINE_I386 0x14c
#define MADEIRA_IMAGE_FILE_MACHINE_AMD64 0x8664
static int madeira_cfg_get(const char *k, char *v, size_t cap) { return 0; }
static int madeira_env_is_locked(const char *k) { return 0; }
static void madeira_config_export(const char *k, const char *v) { setenv(k, v, 1); }
static void export_config_variable(NSString *k, NSString *v) { setenv(k.UTF8String, v.UTF8String, 1); }
static NSString *docsRoot;
#define NSSearchPathForDirectoriesInDomains(...) @[docsRoot]
""" + part(bridge, "static int madeira_font_option(", "/********") + part(
        bridge, "static int madeira_d3dc47_usable(", "/* hoi4-comctl-v6-x64:") + r"""
int main(int argc, char **argv) {
    @autoreleasepool {
        NSString *prefix = [NSString stringWithUTF8String:argv[1]];
        NSString *resources = [NSString stringWithUTF8String:argv[2]];
        docsRoot = [prefix stringByAppendingPathComponent:@"Documents"];
        NSFileManager *fm = NSFileManager.defaultManager;
        if (!strcmp(argv[3], "fonts")) madeira_windows_fonts_prefix(prefix, resources);
        else {
            madeira_optional_runtimes(fm, prefix, resources, YES, YES);
            madeira_bepinex_auto(prefix, "explorer.exe");
            if (getenv("WINEDLLOVERRIDES")) printf("%s", getenv("WINEDLLOVERRIDES"));
        }
    }
    return 0;
}
"""
    (tmp / "fixture.m").write_text(src, encoding="utf-8")
    exe = tmp / "prefix-test"
    subprocess.run(["xcrun", "clang", "-fobjc-arc", "-framework", "Foundation",
                    str(tmp / "fixture.m"), "-o", str(exe)], check=True)
    prefix = tmp / "prefix"
    base = prefix / "drive_c/windows"
    fonts_dir = base / "Fonts"
    env = {k: v for k, v in os.environ.items() if not k.startswith(("MADEIRA_", "WINEDLLOVERRIDES"))}

    def run(mode="fonts", **options):
        return subprocess.check_output([exe, prefix, app, mode], text=True, env={**env, **options})

    run(MADEIRA_CORE_FONTS="2")
    assert len(list(fonts_dir.glob("*.ttf"))) == 21
    times = fonts_dir / "times.ttf"
    user_font = bytes(times.stat().st_size)
    times.write_bytes(user_font)
    run(MADEIRA_CORE_FONTS="1")
    assert not (fonts_dir / "segoeui.ttf").exists()
    run()
    assert list(fonts_dir.glob("*.ttf")) == [times] and times.read_bytes() == user_font
    (fonts_dir / "ARIAL.TTF").write_bytes(b"user font")
    run(MADEIRA_ARIAL_FONT="1")
    run()
    assert (fonts_dir / "ARIAL.TTF").read_bytes() == b"user font" and (fonts_dir / "arialbd.ttf").exists()
    for farm in ("system32", "sysx64", "syswow64"):
        (base / farm).mkdir()
    dx = prefix / "Documents/dxnative"
    dx.mkdir(parents=True)
    (dx / "d3dx9_43.dll").touch()
    (dx / "unrelated.dll").touch()
    assert run("dll", MADEIRA_DX_NATIVES="1") == "d3dx9_43=n,b"
    link = base / "system32/d3dx9_43.dll"
    assert link.resolve() == (dx / link.name).resolve()
    assert run("dll", MADEIRA_DX_NATIVES="1", WINEDLLOVERRIDES="d3dx9_43=b") == "d3dx9_43=b"
    assert not run("dll")
    assert not link.is_symlink() or link.resolve() == (app / "arm64ec-windows" / link.name).resolve()
    print("PASS prefix ownership, pack levels, disabled settings and cached farm refresh")


def wiring():
    catalog = json.loads((app / "Localizable.xcstrings").read_text(encoding="utf-8"))["strings"]
    for key in re.findall(r'\bLF?\("([^"]+)"', runtime + mono):
        assert catalog[key]["localizations"]["zh-Hans"]["stringUnit"]["value"], key
    for screen in ("Library.swift", "SettingsPages.swift"):
        assert "RuntimeOptionsSection()" in (app / screen).read_text(encoding="utf-8")
    assert "PhysXInstaller.setupBatch" in launch and "GOGSetup.batchLines" in runtime
    assert "try sha512(temp) == package.sha512" in runtime and "DOTNET_ROOT_X64" in bridge
    assert "RuntimeLaunch.prepare" in launch and "MADEIRA_VCRT_X64_AUTO" in bcd
    assert "RuntimesAuto.start()" in (app / "MadeiraApp.swift").read_text(encoding="utf-8")
    assert bridge.index("[dllFarmStamp writeToFile:") < bridge.index("madeira_optional_runtimes(fm,")
    assert 'export_config_variable(@"WINEDLLOVERRIDES", list)' in bridge
    assert 'getenv("MADEIRA_WINSXS_COMCTL_NATIVE")' in bridge
    print("PASS runtime wiring and Simplified Chinese catalog")


with tempfile.TemporaryDirectory(prefix="optional-runtimes-") as directory:
    native(Path(directory))
    apple_prefix(Path(directory))
fonts()
wiring()
