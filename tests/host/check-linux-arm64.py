#!/usr/bin/env python3
"""Exercise NativeGuest with offline AArch64 samples and optional Linux root filesystems."""
import argparse
import hashlib
import os
from pathlib import Path
import shutil
import struct
import subprocess
import sys
import tempfile

ROOT = Path(__file__).resolve().parents[2]
CORE = ROOT / "integration/LinuxArm64"
TESTS = ROOT / "tests/linux-arm64"
ENTRIES = "_start loop write_rx exec_rw bad_ptr unknown tls p3_ipc".split()


def tool(name):
    path = shutil.which(name)
    if not path:
        raise SystemExit(f"Missing {name} (install LLVM Clang and LLD)")
    return path


def run(*args):
    subprocess.run(args, check=True, timeout=45)


def check_command(cli, args, output, code=0, error=""):
    env = os.environ.copy()
    env.pop("NG_TRACE", None)
    result = subprocess.run([cli, *args], capture_output=True, timeout=15, env=env)
    actual = (result.stdout, result.returncode, result.stderr)
    assert actual == (output.encode(), code, error.encode()), (args, actual)


THREAD_OUTPUT = "pthread: distinct tids, shared=42, tls=7/42\n"


def check_debian(tmp, cli, directory):
    # Use a private copy so the supplied fixture remains unchanged.
    root = tmp / "debian"
    shutil.copytree(directory, root, symlinks=True)
    if (root / "bin").resolve() != root.resolve() / "bin":
        raise SystemExit("Use the dedicated fetch-glibc.py fixture directory for --debian")
    image = tmp / "debian.ngfs"
    for name in ("pthread", "fork", "dlopen", "signal"):
        run(sys.executable, TESTS / "build-probe.py", "--glibc", "--probe", name,
            root, root / "bin" / (name + "-hello"))
    run(sys.executable, TESTS / "import-rootfs.py", root, image)

    def guest(*args, output="", code=0, error=""):
        check_command(cli, ["--root", image, *args], output, code, error)

    guest("/bin/true")
    guest("/bin/false", code=1)
    guest("/bin/echo", "glibc", output="glibc\n")
    guest("/bin/pthread-hello", output=THREAD_OUTPUT)
    guest("/bin/fork-hello", output="child\nparent: pid=1 child=2 status=10752 token=17\n")
    guest("/bin/dlopen-hello", output="dlopen: libm sqrt=42\n")
    guest("/bin/signal-hello", output="signals: SA_SIGINFO, TLS=42\n")
    guest("/bin/dash", "-c", "(echo child); echo parent", output="child\nparent\n")
    guest("/bin/dash", "-c", '(echo nested | /bin/busybox cat; echo done) | /bin/busybox cat',
          output="nested\ndone\n")
    guest("/bin/dash", "-c", 'trap "echo signal" CHLD; /bin/true; echo done',
          output="signal\ndone\n")
    guest("/bin/dash", "-c", "echo alpha > /tmp/work; echo beta >> /tmp/work; "
          "/bin/busybox cat /tmp/work; /bin/busybox rm /tmp/work; echo done",
          output="alpha\nbeta\ndone\n")
    saved = tmp / "guest.ngov"
    writer = ["--overlay-out", saved, "--root", image, "/bin/dash", "-c",
              "echo saved > /tmp/new && /bin/busybox mv /tmp/new /tmp/state"]
    check_command(cli, writer, "")
    check_command(cli, [*writer[:-1], "echo changed > /tmp/state"], "", 125,
                  "cannot save overlay image\n")
    check_command(cli, ["--overlay-in", saved, "--root", image,
                        "/bin/busybox", "cat", "/tmp/state"], "saved\n")
    print("PASS: writable overlay, rename, exclusive export and fresh-session restore")
    # More than two pipe capacities, with three simultaneous children.
    guest("/bin/dash", "-c", "/bin/busybox seq 1 2500 | /bin/busybox cat | /bin/busybox wc -l",
          output="2500\n")
    guest("/bin/dash", "-c", "/bin/busybox seq 1 2500 | /bin/busybox head -n 1; echo after",
          output="1\nafter\n")
    guest("/bin/dash", "-c", "echo out; echo err >&2; echo end", output="out\nend\n", error="err\n")
    guest("/bin/sh", "-c", "cd /bin && ./echo relative; /bin/false; echo status=$?",
          output="relative\nstatus=1\n")
    guest("/bin/dash", "-c", 'export MARK=preserved; exec /bin/sh -c \'echo "$MARK"\'',
          output="preserved\n")
    guest("/bin/busybox", "ls", "/", output="bin\netc\nlib\nusr\n")
    guest("/nonexistent", code=125, error="load error 14\n")
    # Neither the program nor its PT_INTERP can fall back to the host.
    limited = tmp / "incomplete"
    limited.mkdir()
    shutil.copy2(root / "bin/true", limited / "true")
    missing = tmp / "missing.ngfs"
    run(sys.executable, TESTS / "import-rootfs.py", limited, missing)
    check_command(cli, ["--root", missing, "/true"], "", 125, "load error 15\n")
    print("PASS: Debian glibc, dlopen, pthread, fork/wait, execve, dash pipelines, cwd, env and missing paths")


def check_distribution(tmp, cli, source, distro):
    image = tmp / (distro + ".ngfs")
    run(sys.executable, TESTS / "import-rootfs.py", source, image)
    base = ["--root", image]
    shell = "/bin/bash" if distro == "ubuntu" else "/bin/sh"
    check_command(cli, base + ["/bin/uname", "-m"], "aarch64\n")
    check_command(cli, base + [shell, "-c", "/bin/echo child; echo parent; echo $((6*7))"],
                  "child\nparent\n42\n")
    check_command(cli, base + [shell, "-c", "cd /etc && . ./os-release && echo $ID"], distro + "\n")
    print(f"PASS: {distro} base, {shell}, external command and os-release")


def check_swift(tmp, objects):
    # Run the app's non-UI diagnostic with the host page-size API.
    source = (ROOT / "app/Madeira/LinuxArm64Diagnostic.swift").read_text(encoding="utf-8")
    runner = source[source.index("private func runLinuxArm64Sample()"):source.rindex("#endif")]
    imports = "import Foundation\n"
    if os.name == "nt":
        imports += ("import WinSDK\nfunc getpagesize() -> DWORD { var i = SYSTEM_INFO(); "
                    "GetSystemInfo(&i); return i.dwPageSize }\n")
    else:
        imports += "#if canImport(Darwin)\nimport Darwin\n#else\nimport Glibc\n#endif\n"
    main = tmp / "main.swift"
    main.write_text(imports + runner + '\nlet report = runLinuxArm64Sample()\nprint(report)\n'
                    'precondition(report.contains("PASS") && report.contains("20/20") '
                    '&& report.contains("P3 pipe + wait ✓") && report.contains("P3.5 IPC + mmap + futex ✓"))\n'
                    'let fallback = runP36(cache: nil, method: "No publisher")\n'
                    'precondition(fallback.contains("interpreter only"))\n'
                    'let cache = ng_jit_create_host()\n'
                    'let comparison = runP36(cache: cache, method: "Desktop test")\n'
                    'ng_jit_free(cache)\nprint(comparison)\n'
                    'precondition(comparison.contains("1000034 steps") && !comparison.contains("FAIL"))\n',
                    encoding="utf-8")
    exe = tmp / ("swift-check.exe" if os.name == "nt" else "swift-check")
    run(tool("swiftc"), "-swift-version", "5", "-import-objc-header", CORE / "NativeGuest.h",
        main, *objects, "-o", exe)
    run(exe)


def check_linux(tmp, cli, directory, clang, linker):
    busybox = directory / "busybox"
    release = 'NAME="NativeGuest"\nID=nativeguest\nPRETTY_NAME="NativeGuest ARM64"\n'
    cases = [
        (["echo", "Hello NativeGuest"], "Hello NativeGuest\n"),
        (["uname", "-m"], "aarch64\n"),
        (["ls", "/"], "bin\ndev\netc\nhome\nlib\nproc\ntmp\nusr\n"),
        (["pwd"], "/\n"),
        (["cat", "/etc/os-release"], release),
        (["id", "-u"], "1000\n"),
        (["readlink", "/proc/self/exe"], "/bin/busybox\n"),
        (["grep", "^ID=", "/etc/os-release"], "ID=nativeguest\n"),
        (["expr", "6", "*", "7"], "42\n"),
        (["seq", "1.0", "0.25", "2.0"], "1.00\n1.25\n1.50\n1.75\n2.00\n"),
        (["printf", "%.4f", "3.14159"], "3.1416"),
        (["sh", "-c", "cd /etc && pwd"], "/etc\n"),
        (["sh", "-c", "for i in a b; do echo \"$i\"; done"], "a\nb\n"),
        (["sh", "-c", "echo $((6*7))"], "42\n"),
        (["true"], ""),
    ]

    def expect(args, out, code=0, err=""):
        check_command(cli, args, out, code, err)

    bb = [busybox, "/bin/busybox"]
    for args, output in cases:
        expect(bb + args, output)
    expect(bb + ["false"], "", 1)
    expect(bb + ["cat", "/missing"], "", 1, "cat: can't open '/missing': No such file or directory\n")
    print(f"PASS: {len(cases) + 2} BusyBox command cases (stdout, stderr, exit)")
    libc = directory / "libc.so"
    if not libc.exists():
        print("SKIP: no musl binary supplied")
        return
    obj, elf = tmp / "musl-hello.o", tmp / "musl-hello"
    run(clang, "--target=aarch64-linux-gnu", "-fPIE", "-O2", "-ffreestanding",
        "-c", TESTS / "musl-hello.c", "-o", obj)
    run(linker, "-pie", "--dynamic-linker", "/lib/ld-musl-aarch64.so.1",
        "-L", directory, obj, "-lc", "-o", elf)
    expect([elf, "/bin/hello", "world"], "", 125, "load error 3\n")
    expect(["--musl", libc, elf, "/bin/hello", "world"],
           "musl: world pid=1 tls=42\n" + release, 42)
    print("PASS: musl dynamic loader, TLS, malloc, open/read, printf, exit")
    pthread = tmp / "pthread-musl"
    run(sys.executable, TESTS / "build-probe.py", directory, pthread)
    expect(["--musl", libc, pthread, "/bin/pthread-hello"], THREAD_OUTPUT)
    print("PASS: musl pthread_create/join, shared data, TID and TLS")


def io_sample(tmp, clang, linker, update):
    # Different Clang versions may select different instructions. Guard the
    # checked-in probe's source digest, and run both ELFs against the same result.
    source = TESTS / "p35-io.c"
    digest = hashlib.sha256()
    for path in (source, TESTS / "p3-syscall.h"):
        digest.update(path.read_bytes().replace(b"\r\n", b"\n"))
    stamp = "// p35-io.c + p3-syscall.h SHA-256 " + digest.hexdigest()
    target = CORE / "NGIOSample.inc"
    obj, elf = tmp / "p35-io.o", tmp / "p35-io"
    run(clang, "--target=aarch64-linux-gnu", "-std=c11", "-ffreestanding", "-O2",
        "-fno-stack-protector", "-Wall", "-Wextra", "-Werror", "-c", source, "-o", obj)
    run(linker, "-static", "-z", "max-page-size=4096", "--build-id=none",
        "-e", "_start", obj, "-o", elf)
    if update:
        data = bytearray(elf.read_bytes())
        phoff, = struct.unpack_from("<Q", data, 32)
        stride, count = struct.unpack_from("<HH", data, 54)
        end = phoff + stride * count
        for i in range(count):
            kind, _, offset, _, _, size = struct.unpack_from("<II4Q", data, phoff + i * stride)
            if kind == 1:
                end = max(end, offset + size)
        del data[end:]
        data[40:48] = bytes(8)
        data[58:64] = bytes(6)
        lines = ["// SPDX-License-Identifier: GPL-3.0-or-later",
                 "// Generated by check-linux-arm64.py --update-sample", stamp,
                 "static const uint8_t io_sample[] = {"]
        for i in range(0, len(data), 16):
            lines.append("    " + ", ".join(f"0x{x:02x}" for x in data[i:i+16]) + ",")
        target.write_bytes(("\n".join(lines) + "\n};\n").encode())
    if stamp not in target.read_text(encoding="utf-8").splitlines():
        raise SystemExit("I/O probe source changed. Review and run --update-sample.")
    return elf


def embedded_sample(fixtures):
    # Keep just the program headers and their file-backed bytes. Drop toolchain
    # comments, section metadata and symbols to make the Debug input reproducible.
    image = fixtures[0].read_bytes()
    assert image[:7] == b"\x7fELF\x02\x01\x01"
    assert struct.unpack_from("<HH", image, 16) == (2, 183)
    assert struct.unpack_from("<QQ", image, 24) == (0x960000, 64)
    assert struct.unpack_from("<HH", image, 54) == (56, 2)
    data = bytearray(image[:176])
    data[40:48] = bytes(8)
    data[58:64] = bytes(6)
    for ph, addr, flags, mem in [(64, 0x960000, 5, 0x9e8), (120, 0x962540, 6, 24)]:
        kind, perms, off, va, _, size, memsz, align = struct.unpack_from("<II6Q", image, ph)
        assert (kind, perms, va, memsz, align) == (1, flags, addr, mem, 4096)
        assert off >= len(data) and off + size <= len(image)
        data.extend(bytes(off - len(data)))
        data.extend(image[off:off + size])
    lines = [
        "// SPDX-License-Identifier: GPL-3.0-or-later",
        "// Generated from tests/linux-arm64/guest.S by check-linux-arm64.py --update-sample.",
        "",
        f"static const uint8_t sample[{len(data)}] = {{",
    ]
    for i in range(0, len(data), 12):
        part = data[i:i+12]
        if any(part):
            lines.append(f"    [{i}] = " + ", ".join(f"0x{x:02x}" for x in part) + ",")
    lines += ["};", "", "static const uint64_t entries[] = {"]
    for fixture in fixtures:
        other = fixture.read_bytes()
        if other[:24] != image[:24] or other[32:] != image[32:]:
            raise SystemExit(f"Unexpected ELF differences in {fixture.name}")
        entry, = struct.unpack_from("<Q", other, 24)
        key = "HELLO" if fixture.stem == "_start" else fixture.stem.upper()
        lines.append(f"    [NG_{key}] = 0x{entry:x},")
    lines += ["};", ""]
    return "\n".join(lines)


def main():
    if not __debug__:
        raise SystemExit("Run without python -O so fixture checks are enabled")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--update-sample", action="store_true", help="refresh the embedded Debug sample")
    parser.add_argument("--swift", action="store_true", help="exercise the Swift diagnostic without SwiftUI")
    parser.add_argument("--fixtures", type=Path, help="local trusted BusyBox and optional musl directory")
    parser.add_argument("--debian", type=Path, help="directory prepared by fetch-glibc.py")
    parser.add_argument("--ubuntu", type=Path, help="Ubuntu Base arm64 tar archive")
    parser.add_argument("--alpine", type=Path, help="Alpine minirootfs aarch64 tar archive")
    options = parser.parse_args()
    run(sys.executable, TESTS / "build-p36.py", *(["--update-sample"] if options.update_sample else []))
    clang, linker = tool("clang"), tool("ld.lld")
    with tempfile.TemporaryDirectory(prefix="nativeguest-") as tmp:
        tmp = Path(tmp)
        obj = tmp / "guest.o"
        run(clang, "--target=aarch64-linux-gnu", "-c", TESTS / "guest.S", "-o", obj)
        fixtures = [tmp / (name + ".elf") for name in ENTRIES]
        for path in fixtures:
            run(linker, "-z", "max-page-size=4096", "-T", TESTS / "fixture.ld",
                "-e", path.stem, "--build-id=none", "--no-relax", obj, "-o", path)
        target = CORE / "NGSampleData.inc"
        generated = embedded_sample(fixtures)
        if options.update_sample:
            target.write_bytes(generated.encode("utf-8"))
        if target.read_text(encoding="utf-8") != generated:
            raise SystemExit("Debug sample differs from guest.S. Review and run --update-sample.")
        flags = ["-std=c11", "-Wall", "-Wextra", "-Werror", "-O2", "-I", CORE]
        io_elf = io_sample(tmp, clang, linker, options.update_sample)
        if os.name == "nt":
            flags.append("-fms-runtime-lib=dll")
        objects = []
        for src in sorted(CORE.glob("*.c")):
            obj = tmp / (src.stem + ".o")
            run(clang, *flags, "-c", src, "-o", obj)
            objects.append(obj)

        def build(src):
            exe = tmp / (src.stem + (".exe" if os.name == "nt" else ""))
            libs = ["-lm"] if sys.platform.startswith("linux") else []
            if os.name == "nt":
                libs.append("-Wl,/nodefaultlib:libcmt")
            run(clang, *flags, src, *objects, *libs, "-o", exe)
            return exe

        for src in sorted(TESTS.glob("check-*.c")):
            run(build(src), *(fixtures if src.stem in ("check-session", "check-startup") else []))
        run(sys.executable, TESTS / "test-rootfs-import.py")
        cli = build(TESTS / "run-elf.c")
        for name, expected in [
            ("p3-hello", "p3: pipe socketpair shared wait ok\n"),
            ("p3-futex", "p3: shared futex wait wake ok\n"),
        ]:
            obj, elf = tmp / (name + ".o"), tmp / name
            run(clang, "--target=aarch64-linux-gnu", "-std=c11", "-ffreestanding", "-O2",
                "-Wall", "-Wextra", "-Werror", "-c", TESTS / (name + ".c"), "-o", obj)
            run(linker, "-static", "-z", "max-page-size=4096", "-e", "_start", obj, "-o", elf)
            check_command(cli, [elf, "/bin/" + name], expected)
            print("PASS: AArch64", expected.strip())
        check_command(cli, [io_elf, "/bin/p35-io"], "p35: fd transfer, mapped file and timeout ok\n")
        print("PASS: AArch64 file transfer, shared mapping, epoll and timed futex")
        if options.fixtures:
            check_linux(tmp, cli, options.fixtures.resolve(), clang, linker)
        if options.debian:
            check_debian(tmp, cli, options.debian.resolve())
        for distro in ("ubuntu", "alpine"):
            source = getattr(options, distro)
            if source:
                check_distribution(tmp, cli, source, distro)
        if options.swift:
            check_swift(tmp, objects)


if __name__ == "__main__":
    main()
