#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Compare identical test ELFs on NativeGuest and a local ARM64 Linux kernel."""
import argparse
import hashlib
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import sys
import tempfile

HERE = Path(__file__).resolve().parent
CORE = HERE.parents[1] / "integration/LinuxArm64"
ASM = "_start tls bad_ptr unknown p3_ipc".split()
PROBES = ["p3-hello", "p3-futex", "reference-memory", "p35-io"]
EXPECTED = {
    "_start": (42, b"hello from linux-arm64\n"),
    "tls": (42, b""),
    "bad_ptr": (242, b""),
    "unknown": (218, b""),
    "p3_ipc": (0, b"p3 ipc ok\n"),
    "p3-hello": (0, b"p3: pipe socketpair shared wait ok\n"),
    "p3-futex": (0, b"p3: shared futex wait wake ok\n"),
    "reference-memory": (0, bytes.fromhex("341f34f2")),
    "p35-io": (0, b"p35: fd transfer, mapped file and timeout ok\n"),
    "p36": (42, b"p36 jit workload ok\n"),
}
FLAGS = ["-std=c11", "-O2", "-Wall", "-Wextra", "-Werror"]


def build_elf(tmp, name, source, entry="_start"):
    obj = tmp / (name + ".o")
    asm = source.suffix == ".S"
    options = ["-I", tmp] if asm else [*FLAGS, "-ffreestanding", "-fno-stack-protector", "-I", tmp]
    if source.name == "jit-native.S":
        options.append("-DNG_JIT_EXTENDED")
    subprocess.run(["clang", "--target=aarch64-linux-gnu", *options, "-c", source, "-o", obj],
                   check=True, timeout=30)
    layout = ["-T", HERE / "fixture.ld", "--no-relax"] if source.name == "guest.S" else []
    subprocess.run([shutil.which("ld.lld") or "ld.lld", "-static", "-z", "max-page-size=4096", "--build-id=none",
                    *layout, "-e", entry, obj, "-o", tmp / name], check=True, timeout=30)


def build_cli(tmp, source="run-elf"):
    windows = os.name == "nt"
    cli = tmp / (source + (".exe" if windows else ""))
    options = ["-fms-runtime-lib=dll", "-Wl,/nodefaultlib:libcmt"] if windows else ["-lm"]
    subprocess.run(["clang", *FLAGS, "-I", CORE, HERE / (source + ".c"), *sorted(CORE.glob("*.c")),
                    *options, "-o", cli], cwd=tmp, check=True, timeout=120)
    return cli


def initramfs(tmp, samples):
    # Linux newc initramfs, with no host mounts or userspace beyond these files.
    archive = bytearray()

    def add(name, mode, data=b"", device=(0, 0)):
        encoded = name.encode("ascii") + b"\0"
        fields = [len(archive) + 1, mode, 0, 0, 1, 0, len(data), 0, 0, *device, len(encoded), 0]
        archive.extend(b"070701" + b"".join(b"%08x" % v for v in fields) + encoded)
        archive.extend(bytes(-len(archive) % 4))
        archive.extend(data)
        archive.extend(bytes(-len(archive) % 4))

    add("dev", 0o040755)
    add("tmp", 0o041777)
    add("dev/console", 0o020600, device=(5, 1))
    cases = ", ".join('"/' + name + '"' for name in samples)
    (tmp / "reference-cases.h").write_text("static const char *const cases[] = {" + cases + "};\n")
    build_elf(tmp, "init", HERE / "reference-init.c")
    for name in ["init", *samples]:
        add(name, 0o100755, (tmp / name).read_bytes())
    add("TRAILER!!!", 0)
    archive.extend(bytes(-len(archive) % 512))
    path = tmp / "initramfs.cpio"
    path.write_bytes(archive)
    return path


def linux_vm(tmp, samples, qemu, kernel):
    ramdisk = initramfs(tmp, samples)
    print("ARM64 Linux under QEMU system emulation, kernel SHA-256",
          hashlib.sha256(kernel.read_bytes()).hexdigest())
    args = [qemu, "-machine", "virt", "-cpu", "cortex-a72", "-accel", "tcg,thread=single,tb-size=32",
            "-m", "256", "-no-reboot",
            "-display", "none", "-serial", "stdio", "-monitor", "none", "-nic", "none",
            "-kernel", kernel, "-initrd", ramdisk, "-append", "console=ttyAMA0 panic=1 quiet"]
    for attempt in range(1, 6):
        proc = subprocess.run(args, capture_output=True, timeout=60)
        # Some 32-bit Windows QEMU 7.2 processes crash at the first SIMD use.
        # Only retry the host exception. Never retry a guest result or mismatch.
        if os.name != "nt" or proc.returncode != 0xC0000005 or attempt == 5:
            break
        print(f"QEMU host process exited 0xC0000005, restarting VM ({attempt}/4)", file=sys.stderr)
    text = proc.stdout.decode(errors="replace").replace("\r", "")
    if proc.returncode or "NGREF done\n" not in text:
        raise SystemExit(f"ARM64 boot or test failed (QEMU exit {proc.returncode})\n"
                         + proc.stderr.decode(errors="replace") + text)
    identity = re.search(r"^NGKERNEL (Linux \S+ aarch64)$", text, re.MULTILINE)
    if not identity:
        raise SystemExit("Missing ARM64 Linux uname record\n" + text)
    print("Reference kernel:", identity.group(1))
    records = re.findall(r"^NGREF /(\S+) ([0-9a-f]{4}) ([0-9a-f]*)$", text, re.MULTILINE)
    if [name for name, _, _ in records] != samples:
        raise SystemExit("Incomplete or unexpected results\n" + text)
    return {name: (linux_exit(int(status, 16)), bytes.fromhex(data))
            for name, status, data in records}


def linux_exit(status):
    return -(status & 127) if status & 127 else status >> 8


def run(*args):
    env = dict(os.environ)
    env.pop("NG_TRACE", None)
    result = subprocess.run(args, timeout=20, capture_output=True, env=env)
    if result.stderr:
        raise SystemExit(result.stderr.decode(errors="replace"))
    return result.returncode, result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--qemu", default="qemu-system-aarch64")
    parser.add_argument("--kernel", type=Path, help="uncompressed AArch64 Linux Image, 4 KiB pages")
    parser.add_argument("--native-probe", type=Path, help="additional trusted Linux-only ELF (VM mode)")
    parser.add_argument("--jit", action="store_true", help="check fresh ARM64 scalar and NEON blocks against native instructions")
    args = parser.parse_args()
    samples = ASM + PROBES + ["p36"]
    with tempfile.TemporaryDirectory(prefix="nativeguest-ref-") as directory:
        tmp = Path(directory)
        for name in ASM:
            build_elf(tmp, name, HERE / "guest.S", name)
        for name in PROBES:
            build_elf(tmp, name, HERE / (name + ".c"))
        build_elf(tmp, "p36", HERE / "p36.S")
        if args.jit:
            emitter = build_cli(tmp, "reference-jit")
            ops = subprocess.check_output([emitter], timeout=20)
            (tmp / "jit-extended.inc").write_bytes(ops)
            build_elf(tmp, "jit", HERE / "jit-native.S")
            samples.insert(0, "jit")
        if args.kernel:
            if args.native_probe:
                (tmp / "extra").write_bytes(args.native_probe.read_bytes())
            ref = linux_vm(tmp, samples + (["extra"] if args.native_probe else []),
                           args.qemu, args.kernel)
            if args.native_probe:
                if ref["extra"][0]:
                    raise SystemExit(f"Extra ARM64 probe failed: {ref['extra']}")
                print("PASS additional Linux-only probe", ref["extra"])
        else:
            if (args.native_probe or sys.platform != "linux" or platform.machine() != "aarch64"
                    or os.sysconf("SC_PAGE_SIZE") != 4096):
                parser.error("Use 4 KiB AArch64 Linux or provide --kernel and --qemu")
            print("Linux", platform.machine(), platform.release(), "direct execution")
            ref = {name: run(tmp / name) for name in samples}
        if args.jit:
            if ref["jit"] != (0, b"arm64 jit code ok\n"):
                raise SystemExit(f"ARM64 JIT emission check failed: {ref['jit']!r}")
            print("PASS ARM64 Linux scalar and NEON blocks matched all 31 GPRs and 32 vector registers")
            samples.remove("jit")
        cli = build_cli(tmp)
        for name in samples:
            actual = run(cli, tmp / name, "/" + name)
            if ref[name] != EXPECTED[name]:
                raise SystemExit(f"{name}: Linux {ref[name]!r} != expected {EXPECTED[name]!r}")
            if actual != ref[name]:
                raise SystemExit(f"{name}: Linux {ref[name]!r} != NativeGuest {actual!r}")
            print(f"PASS {name} exit={actual[0]} stdout={actual[1]!r}")
        print(f"{len(samples)}/{len(samples)} identical Linux and NativeGuest results")


if __name__ == "__main__":
    main()
