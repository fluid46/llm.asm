#!/usr/bin/env python3
"""amd_fw_pack.py - build a single AMD_FW.BIN container from the BC-250 blobs.

The bare-metal loader has no filesystem code for seven separate files, so the
seven amdgpu blobs are packed into one container that the driver parses with
amd_fw.asm. The container holds the *whole* blob (the driver applies
ucode_offset/jt_offset from the header at runtime via amd_fw_parse).

Format (little endian):
  0x00  u32 magic  = 'AMDF'
  0x04  u32 version = 1
  0x08  u32 count
  0x0c  u32 total_size
  0x10  entries[count]: { u32 offset, u32 size }   (offset from container start)
  ...   blobs, each 4 KiB aligned
Fixed id order: 0 pfp, 1 me, 2 ce, 3 mec, 4 rlc, 5 sdma, 6 sdma1.

Usage: amd_fw_pack.py --out AMD_FW.BIN --dir /path/to/blobs [--dump]
"""
import argparse, os, struct, sys

IDS = ["pfp", "me", "ce", "mec", "rlc", "sdma", "sdma1"]
MAGIC = 0x46444d41  # 'AMDF'
ALIGN = 4096


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--dir", required=True, help="dir with cyan_skillfish2_<id>.bin")
    ap.add_argument("--prefix", default="cyan_skillfish2_")
    ap.add_argument("--dump", action="store_true")
    a = ap.parse_args()

    blobs = []
    for k in IDS:
        p = os.path.join(a.dir, f"{a.prefix}{k}.bin")
        if not os.path.exists(p):
            sys.exit(f"missing {p}")
        blobs.append(open(p, "rb").read())

    count = len(IDS)
    hdr = 0x10 + 8 * count
    off = (hdr + ALIGN - 1) & ~(ALIGN - 1)
    entries = []
    body = bytearray()
    for b in blobs:
        pad = off + len(body)
        pad = (pad + ALIGN - 1) & ~(ALIGN - 1)
        cur = off + len(body)
        if pad > cur:
            body += b"\0" * (pad - cur)
        entries.append((off + len(body), len(b)))
        body += b
    total = off + len(body)

    out = bytearray(total)
    struct.pack_into("<IIII", out, 0, MAGIC, 1, count, total)
    for i, (o, s) in enumerate(entries):
        struct.pack_into("<II", out, 0x10 + 8 * i, o, s)
    out[off:off + len(body)] = body
    open(a.out, "wb").write(out)

    if a.dump:
        print(f"AMD_FW.BIN {total} bytes, {count} entries")
        for k, (o, s) in zip(IDS, entries):
            print(f"  {k:<5} off=0x{o:06x} size={s}")


if __name__ == "__main__":
    main()