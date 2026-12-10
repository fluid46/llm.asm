#!/usr/bin/env python3
"""Flag writes to callee-saved registers that are not protected by a push.

Two of the three regressions that cost a hardware cycle on 2026-12-10 were exactly this:
an unpreserved r15 in the probe path (which broke PSP firmware staging, marker 0x8f2) and
an earlier marker that clobbered rsi/rcx. Both were invisible to the functional tests and
both were caught only by a failed boot.

Heuristic, not a proof: it tracks push/pop per label and reports writes to rbx/rbp/r12-r15
that happen before any push of that register. Run over the driver sources.
"""
import re
import sys
from pathlib import Path

CALLEE = {"rbx", "rbp", "r12", "r13", "r14", "r15"}
FILES = sorted((Path(__file__).resolve().parent.parent / "drivers" / "amd_gfx1013").glob("*.asm")) + \
        sorted((Path(__file__).resolve().parent.parent / "drivers" / "amd_gfx1013").glob("*.inc"))

def scan(path):
    bad, label, pushed = [], None, set()
    for i, line in enumerate(path.read_text(errors="replace").splitlines(), 1):
        l = line.split(";")[0].strip().lower()
        if not l:
            continue
        m = re.match(r"^(?:api\s+)?([a-z_][\w]*)\s*:", l)
        if m:
            label, pushed = m.group(1), set()
        m = re.match(r"push\s+(\w+)", l)
        if m:
            pushed.add(m.group(1)); continue
        m = re.match(r"pop\s+(\w+)", l)
        if m:
            pushed.discard(m.group(1)); continue
        m = re.match(r"mov\s+(r(?:bx|bp|1[2-5]))\s*,", l)
        if m and m.group(1) not in pushed:
            bad.append((i, label, m.group(1), l))
    return bad

def main():
    total = 0
    for f in FILES:
        for i, label, reg, text in scan(f):
            print(f"{f.name}:{i}: {label}: writes {reg} without pushing it  ({text})")
            total += 1
    if total:
        print(f"\nFAIL: {total} unprotected callee-saved write(s) - a caller's state may be clobbered")
        return 1
    print("ok: no unprotected callee-saved writes in the driver sources")
    return 0

if __name__ == "__main__":
    sys.exit(main())
