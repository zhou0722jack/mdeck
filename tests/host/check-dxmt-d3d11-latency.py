#!/usr/bin/env python3
"""Host regression for build/dxmt-patches/0004-d3d11-getdata-backoff-and-latency.patch."""
import os
import pathlib
import struct
import subprocess
import tempfile

ROOT = pathlib.Path(__file__).resolve().parents[2]
PATCH = ROOT / "build/dxmt-patches/0004-d3d11-getdata-backoff-and-latency.patch"
README = ROOT / "build/dxmt-patches/README.md"
DLLS = [
    ROOT / "app/Madeira/arm64ec-windows/d3d11.dll",
    ROOT / "app/Madeira/aarch64-windows/d3d11.dll",
]


def run(cmd, cwd=None):
    res = subprocess.run(cmd, cwd=cwd, capture_output=True, text=True)
    if res.returncode != 0:
        raise AssertionError(f"Command failed ({res.returncode}): {cmd}\n{res.stdout}\n{res.stderr}")
    return res.stdout


def pe_imports(data: bytes) -> list[str]:
    pe_off = struct.unpack_from("<I", data, 0x3C)[0]
    _, num_sections, _, _, _, opt_size, _ = struct.unpack_from("<HHIIIHH", data, pe_off + 4)
    opt_off = pe_off + 24
    import_rva, import_size = struct.unpack_from("<II", data, opt_off + 120)
    sections = []
    sec_off = opt_off + opt_size
    for i in range(num_sections):
        _, v_size, v_addr, raw_size, raw_ptr = struct.unpack_from("<8sIIII", data, sec_off + i * 40)
        sections.append((v_addr, max(v_size, raw_size), raw_ptr))

    def rva_to_off(rva: int):
        for va, span, raw in sections:
            if va <= rva < va + span:
                off = raw + (rva - va)
                if off < len(data):
                    return off
        return None

    dlls = []
    if import_rva and import_size:
        off = rva_to_off(import_rva)
        while off is not None and off + 20 <= len(data):
            ilookup, _, _, name_rva, first_thunk = struct.unpack_from("<IIIII", data, off)
            if ilookup == 0 and name_rva == 0 and first_thunk == 0:
                break
            noff = rva_to_off(name_rva)
            if noff is not None:
                end = data.index(b"\0", noff)
                dlls.append(data[noff:end].decode("ascii", errors="replace").lower())
            off += 20
    return dlls


def main():
    assert PATCH.is_file(), f"Missing {PATCH}"
    patch_text = PATCH.read_text(encoding="utf-8")
    readme_text = README.read_text(encoding="utf-8")
    assert "0004-d3d11-getdata-backoff-and-latency.patch" in readme_text

    # 1. Verify key invariants in patch source
    required_tokens = [
        "MADEIRA_D3D11_GETDATA_BACKOFF",
        "MADEIRA_D3D11_MAX_LATENCY",
        "NtDelayExecution",
        "SleepShortUs",
        "GetDataBackoffEnabled",
        "GetMadeiraMaxFrameLatencyCap",
        "GetMadeiraSwapchainLatencyCap",
        "kEventStallThreshold = 8",
        "last_poll_async_",
        "poll_spin_count_",
    ]
    for tok in required_tokens:
        assert tok in patch_text, f"Missing token {tok!r} in {PATCH.name}"

    # 2. Verify full DXMT patch stack applies & reverts cleanly on a scratch copy of dxmt
    with tempfile.TemporaryDirectory(prefix="mdeck-dxmt-0004-") as td:
        tmp = pathlib.Path(td)
        dxmt_copy = tmp / "dxmt"
        dxmt_copy.mkdir()
        archive = subprocess.check_output(["git", "-C", str(ROOT / "dxmt"), "archive", "HEAD"])
        subprocess.run(["tar", "-xf", "-", "-C", str(dxmt_copy)], input=archive, check=True)
        patches = sorted((ROOT / "build/dxmt-patches").glob("*.patch"))
        assert PATCH.name in [p.name for p in patches], [p.name for p in patches]
        for p in patches:
            run(["git", "apply", "--check", str(p)], cwd=dxmt_copy)
            run(["git", "apply", str(p)], cwd=dxmt_copy)
        # Verify GetData() in patched d3d11_context_imm.cpp does not hold device mutex during SleepShortUs
        imm_src = (dxmt_copy / "src/d3d11/d3d11_context_imm.cpp").read_text(encoding="utf-8")
        gd_start = imm_src.index("GetData(ID3D11Asynchronous *pAsync")
        gd_end = imm_src.index("Flush() override", gd_start)
        gd_body = imm_src[gd_start:gd_end]
        assert "lock_guard" not in gd_body and "unique_lock" not in gd_body, "GetData must not hold mutex across backoff sleep"
        assert "SleepShortUs(" in gd_body and "this_thread::yield();" in gd_body
        for p in reversed(patches):
            run(["git", "apply", "--reverse", "--check", str(p)], cwd=dxmt_copy)
            run(["git", "apply", "--reverse", str(p)], cwd=dxmt_copy)

    # 3. Verify compiled d3d11.dll binaries embed the new markers and valid Wine builtin PE structure
    for dll in DLLS:
        assert dll.is_file(), f"Missing {dll}"
        data = dll.read_bytes()
        assert data[:2] == b"MZ", f"{dll} is not a PE binary"
        assert b"Wine builtin DLL" in data[:0x1000], f"{dll} missing Wine builtin DLL stamp"
        for marker in (b"MADEIRA_D3D11_GETDATA_BACKOFF", b"MADEIRA_D3D11_MAX_LATENCY", b"NtDelayExecution"):
            assert marker in data, f"{dll.relative_to(ROOT)} missing marker {marker!r}"
        imports = pe_imports(data)
        assert "winemetal.dll" in imports, f"{dll.relative_to(ROOT)} imports={imports}"
        print(f"PASS {dll.relative_to(ROOT)}: size={len(data)} imports={len(imports)}")

    # 4. Verify live dxmt submodule working tree is clean
    dxmt_status = run(["git", "-C", str(ROOT / "dxmt"), "status", "--porcelain"]).strip()
    assert dxmt_status == "", f"dxmt submodule dirty:\n{dxmt_status}"
    print("PASS: DXMT 0004 patch stack, lock discipline, and rebuilt d3d11.dll binaries verified")


if __name__ == "__main__":
    main()
