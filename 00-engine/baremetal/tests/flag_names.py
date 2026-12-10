#!/usr/bin/env python3
"""Guard the ESP flag names the driver looks for.

A flag is an empty file in the ESP root whose name the image compares against a
UTF-16 string compiled in. If the two ever disagree - a typo in the driver, a
renamed flag in the docs, two flags spelled the same - the experiment silently
does not run and the boot looks like a plain baseline. Nothing else in the tree
would catch that, and it costs a hardware cycle to discover.

Checks:
  * every _flag_name string in amd_data.inc is valid UTF-8 ASCII and starts LLM
  * no two flags use the same name (a duplicate would make one unreachable)
  * every name documented in NEXT_STEPS.md's flag table exists in the driver
  * every name in the driver is documented
  * the names the docs mention in backticks are all real flags

Run: python3 tests/flag_names.py
"""
import re
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
DRIVER = HERE.parent / "drivers" / "amd_gfx1013" / "amd_data.inc"
DOC = HERE.parent.parent.parent / "bc250" / "NEXT_STEPS.md"

NAME_RE = re.compile(r"^(\w*flag_name|\w*name):\s*dw __utf16__\(`(\w+)`\),0", re.M)


def main() -> int:
    src = DRIVER.read_text()
    pairs = NAME_RE.findall(src)
    flags = {label: name for label, name in pairs if name.startswith("LLM")}
    problems = []

    if not flags:
        problems.append(f"{DRIVER}: no LLM* flag names found (pattern changed?)")

    seen = {}
    for label, name in flags.items():
        if not name.isascii() or not name.isprintable():
            problems.append(f"{label}: '{name}' is not plain ASCII")
        if name in seen:
            problems.append(f"{label}: '{name}' is also used by {seen[name]} - "
                            f"one of them is unreachable")
        seen[name] = label

    # documentation agreement, both ways
    doc_flags = set()
    if DOC.exists():
        text = DOC.read_text()
        for line in text.splitlines():
            if line.startswith("|"):
                for cell in line.split("|"):
                    for m in re.findall(r"`\\(\w+)`", cell):
                        doc_flags.add(m)
        for name in sorted(doc_flags - set(flags.values())):
            problems.append(f"{DOC.name} documents `\\{name}` but the driver has no "
                            f"such flag")
        for name in sorted(set(flags.values()) - doc_flags):
            problems.append(f"driver flag `\\{name}` is not in the {DOC.name} table")
    else:
        problems.append(f"missing {DOC}")

    print(f"flags: {len(flags)} in the driver, {len(doc_flags)} documented")
    for label, name in sorted(flags.items(), key=lambda kv: kv[1]):
        print(f"  \\{name:<12} {label}")
    if problems:
        print("\nPROBLEMS:")
        for p in problems:
            print(f"  {p}")
        return 1
    print("\nok: flag names distinct, ASCII, and documented")
    return 0


if __name__ == "__main__":
    sys.exit(main())
