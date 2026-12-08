#!/usr/bin/env python3
"""Decode a \\LLMR<tag>.DAT register dump written by the bare-metal image.

Usage: decode_regdump.py FILE [FILE ...]

The image samples its register table right before each step that can wedge, so
the last file on the ESP that is complete shows what the hardware looked like
immediately before the hang. Format: 'MRG1' | tag | count | count pairs of
(dword offset, dword value).
"""
import struct
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
from pci_regdump import REGS  # noqa: E402  (same table, one source of truth)

NAMES = {off: name for name, off, _fields in REGS}

TAGS = {
    1: "cold: MMIO bound, nothing written yet",
    2: "after rlc_stop + CG/PG off",
    3: "after RLC_GPM_UCODE_ADDR=0x2000, before the first data dword",
}


def decode(path):
    raw = Path(path).read_bytes()
    if len(raw) < 12 or raw[:4] != b"MRG1":
        print(f"{path}: not an MRG1 dump ({len(raw)} bytes)")
        return 1
    tag, count = struct.unpack_from("<II", raw, 4)
    print(f"== {path}  tag={tag} ({TAGS.get(tag, '?')})  {count} registers")
    if len(raw) < 12 + 8 * count:
        print(f"   truncated: expected {12 + 8 * count} bytes, got {len(raw)}")
    for i in range(min(count, (len(raw) - 12) // 8)):
        off, value = struct.unpack_from("<II", raw, 12 + i * 8)
        print(f"   {NAMES.get(off, '?'):32} 0x{off:05x}  0x{value:08x}")
    return 0


if __name__ == "__main__":
    if len(sys.argv) < 2:
        sys.exit(__doc__)
    sys.exit(max(decode(p) for p in sys.argv[1:]))
