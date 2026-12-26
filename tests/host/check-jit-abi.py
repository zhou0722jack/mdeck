#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Compile the public JIT ABI for five targets and inspect emitted ARM64 blocks."""

import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile

CORE = Path(__file__).resolve().parents[2] / "integration" / "LinuxArm64"
FLAGS = ["-std=c11", "-Wall", "-Wextra", "-Werror", "-O2", "-I", CORE]

# The callback is deliberately a tail call. Its first argument already holds
# the register file, while its second argument is the entry to dispatch.
CALLER = """
#include "GuestJIT.h"
_Static_assert(sizeof(NGJITEntry) == 8 && sizeof(NGJITHooks) == 24, "LP64 pointers");
_Static_assert(offsetof(NGJITHooks, publish) == 8 && offsetof(NGJITHooks, release) == 16,
               "publisher callback layout");
void call_entry(uint64_t *file, NGJITEntry fn) { fn(file); }
uint64_t read_last(uint64_t *file) { return file[30]; }
"""

TARGETS = {
    "arm64-apple-ios18.0": (r"br\s+x1", r"ldr\s+x0,\s*\[x0,\s*#240\]"),
    "arm64e-apple-ios18.0": (r"braaz\s+x1", r"ldr\s+x0,\s*\[x0,\s*#240\]"),
    "aarch64-linux-gnu": (r"br\s+x1", r"ldr\s+x0,\s*\[x0,\s*#240\]"),
    "x86_64-pc-windows-msvc": (r"jmpq?\s+\*%rdx", r"240\(%rcx\)"),
    "x86_64-linux-gnu": (r"jmpq?\s+\*%rsi", r"240\(%rdi\)"),
}

PROBE = r"""
#include "NativeGuest.c"
#include <stdio.h>
#include <assert.h>

_Static_assert(NG_CODE_BYTES <= 64 * 1024, "arena exceeds four 16 KiB host pages");
_Static_assert(NG_CODE_STRIDE % NG_CODE_ALIGN == 0, "unaligned slot");
_Static_assert(NG_CODE_SLOTS > NG_JIT_SLOTS, "no spare slot for replacement");

int main(void) {
    printf("arena %u %u %u\n", NG_CODE_SLOTS, NG_CODE_STRIDE, NG_CODE_BYTES);
    for (unsigned vector = 0; vector <= 1; ++vector) {
        for (unsigned pass = 0; pass < 32; ++pass) {
            uint32_t ops[NG_JIT_MAX_OPS];
            uint8_t block[NG_JIT_BUFFER + 16];
            memset(block, 0xa5, sizeof block);
            for (unsigned i = 0; i < NG_JIT_MAX_OPS; ++i) {
                unsigned rd = (pass + i) % (vector ? 32 : 31);
                unsigned rn = (pass + 7 * i) & 31u, rm = (pass + 11 * i) & 31u;
                uint32_t base = vector ? 0x4e208400u : 0x8b000000u;
                ops[i] = base | (rm << 16) | (rn << 5) | rd;
            }
            size_t n = vector ? ng_jit_emit_vector_arm64(ops, NG_JIT_MAX_OPS, block)
                              : ng_jit_emit_arm64(ops, NG_JIT_MAX_OPS, block);
            assert(n && n <= NG_JIT_BUFFER && n % 4 == 0);
            for (size_t i = n; i < sizeof block; ++i) assert(block[i] == 0xa5);
            printf("%u", vector);
            for (size_t i = 0; i < n; i += 4) {
                uint32_t word;
                memcpy(&word, block + i, sizeof word);
                printf(" %08x", (unsigned)word);
            }
            puts("");
        }
    }
}
"""


def check_caller(tmp):
    for target, patterns in TARGETS.items():
        # No SDK headers are needed to exercise the C ABI itself.
        args = ["clang", *FLAGS, "--target=" + target, "-ffreestanding",
                "-isysroot", tmp, "-S", "-x", "c", "-", "-o", "-"]
        assembly = subprocess.check_output(args, input=CALLER, text=True, timeout=30)
        if not all(re.search(p, assembly) for p in patterns):
            raise SystemExit(f"Unexpected calling convention on {target}\n{assembly}")
        print("PASS public callback ABI", target)


def check_publisher():
    # This is a source-level guard for paths we cannot execute on every host.
    publisher = (CORE / "GuestPublisher.inc").read_text(encoding="utf-8")
    pac = publisher.split("#if defined(__arm64e__)", 1)[-1].split("#else", 1)[0]
    if pac.count("return NULL;") != 2 or "ng_jit_create_arena(" not in pac:
        raise SystemExit("arm64e requires an independently verified pointer-authentication ABI")
    sync = publisher.split("static bool ng_code_sync(", 1)[-1].split("\n}", 1)[0]
    for instruction in ["FlushInstructionCache(", "sys_dcache_flush(rw,",
                        "sys_icache_invalidate(rx,", "__builtin___clear_cache((char *)rx"]:
        if instruction not in sync:
            raise SystemExit("Missing publisher cache operation: " + instruction)
    if sync.index("sys_dcache_flush") > sync.index("sys_icache_invalidate"):
        raise SystemExit("Synchronize the writable view before the executable view")
    print("PASS source checks for arm64e fallback and platform cache synchronization")


def check_block(vector, words):
    if words[0] != 0xd503245f or words[-1] != 0xd65f03c0:
        raise SystemExit("ARM64 leaf must start with BTI C and end in RET")
    arithmetic = 0
    for op in words[1:-1]:
        rd, rn, rm = op & 31, op >> 5 & 31, op >> 16 & 31
        offset = op >> 10 & 4095
        if vector:
            if op & 0xffc00000 in (0x3dc00000, 0x3d800000):  # LDR/STR Q
                if rn == 0 and rd in (0, 1) and offset < 32:
                    continue
            if op & 0xffe0fc00 == 0x4e208400 and {rd, rn, rm} <= {0, 1}:
                arithmetic += 1
                continue
        else:
            if op & 0xffc00000 in (0xf9400000, 0xf9000000):  # LDR/STR X
                if rn == 0 and 1 <= rd <= 15 and offset < 31:
                    continue
            if op & 0xffe0fc00 == 0x8b000000 and 1 <= rd <= 15:
                if all(1 <= reg <= 15 or reg == 31 for reg in (rn, rm)):
                    arithmetic += 1
                    continue
        raise SystemExit(f"Unexpected ARM64 register or operation 0x{op:08x}")
    if arithmetic != 16:
        raise SystemExit(f"Expected 16 adds, got {arithmetic}")


def check_emission(tmp):
    source = tmp / "abi.c"
    source.write_text(PROBE, encoding="ascii")
    exe = tmp / ("abi.exe" if os.name == "nt" else "abi")
    others = sorted(p for p in CORE.glob("*.c") if p.name != "NativeGuest.c")
    libs = ["-lm"] if sys.platform.startswith("linux") else []
    subprocess.run(["clang", *FLAGS, source, *others, *libs, "-o", exe],
                   check=True, cwd=tmp, timeout=120)
    lines = subprocess.check_output([exe], text=True, timeout=20).splitlines()
    if len(lines) != 65:
        raise SystemExit("Incomplete emitter results")
    for i, line in enumerate(lines[1:]):
        values = [int(value, 16) for value in line.split()]
        if values[0] != i // 32:
            raise SystemExit("Incorrect emitter selection")
        check_block(bool(values[0]), values[1:])
    print("PASS 64 emitted ARM64 blocks, scalar and vector register spans, BTI C, RET")
    print("PASS", lines[0], "(slots, stride, bytes), fits 4 x 16 KiB")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory(prefix="nativeguest-abi-") as directory:
        check_caller(Path(directory))
        check_publisher()
        check_emission(Path(directory))
