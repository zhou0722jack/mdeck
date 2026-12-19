#!/usr/bin/env python3
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
DIR = ROOT / "app/Madeira/x86_64-vcruntime"

sys.path.insert(0, str(ROOT / "tools/build"))
from vcruntime import FILES, valid


def main():
    strict = "--strict" in sys.argv

    if not DIR.exists():
        if strict:
            print(f"error: {DIR} does not exist", file=sys.stderr)
            sys.exit(1)
        print(f"Directory {DIR} does not exist, skipping check")
        sys.exit(0)

    existing = [f for f in FILES if (DIR / f).is_file()]
    if not existing:
        if strict:
            print("error: no vcruntime dlls present", file=sys.stderr)
            sys.exit(1)
        print(f"No vcruntime dlls present in {DIR} (clean checkout)")
        sys.exit(0)

    missing = [f for f in FILES if not (DIR / f).is_file()]
    if missing:
        print("Missing runtime DLLs:", file=sys.stderr)
        for m in missing:
            print("  -", m, file=sys.stderr)
        sys.exit(1)

    bad_sig = []
    for f in FILES:
        if not valid(DIR / f):
            bad_sig.append(f)

    if bad_sig:
        print("Files with wrong architecture or invalid certificate table:", file=sys.stderr)
        for b in bad_sig:
            print("  -", b, file=sys.stderr)
        sys.exit(1)

    print(f"ok: check-vcruntime passed ({len(FILES)} files verified, signature payload present)")

if __name__ == "__main__":
    main()
