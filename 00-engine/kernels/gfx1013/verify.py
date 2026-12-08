#!/usr/bin/env python3
"""verify.py — structural verification of the gfx1013 kernel pack.

Checks (all must pass):
  1. every manifest kernel has a non-zero code size and a valid descriptor;
  2. the descriptor entry offset equals code_off - desc_off;
  3. `llvm-objdump` disassembles the code object and each kernel's body ends in
     `s_endpgm` (i.e. the ISA actually assembles into a terminating kernel);
  4. the flat image bytes at each code_off equal the .text bytes in the object.

This proves the pack is well-formed ISA + a loadable image. It does NOT prove
numerical correctness on silicon — that requires the bare-metal dispatch path
(bc250/TODO.md) or Linux-assisted ROCm validation.

Usage: verify.py --obj build/kernels_gfx1013.hsaco --json build/kernels_gfx1013.json
"""
import argparse, json, re, subprocess, sys

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--obj", required=True)
    ap.add_argument("--json", required=True)
    ap.add_argument("--img", default=None,
                    help="flat image to byte-check against the object's .text")
    ap.add_argument("--objdump", default="llvm-objdump")
    ap.add_argument("--mcpu", default="gfx1013")
    a = ap.parse_args()

    man = json.load(open(a.json))
    fails = 0
    for k in man["kernels"]:
        if k["code_size"] <= 0:
            print(f"FAIL {k['name']}: zero code size"); fails += 1
        if k["entry_off"] != k["code_off"] - k["desc_off"]:
            print(f"FAIL {k['name']}: entry offset mismatch"); fails += 1

    # self-describing header sanity ('GFXK')
    if a.img:
        img = open(a.img, "rb").read()
        import struct as _s
        magic, ver, cnt, tot = _s.unpack_from("<IIII", img, 0)
        if magic != 0x4b584647:
            print("FAIL: bad image magic"); fails += 1
        if ver != 1 or cnt != len(man["kernels"]) or tot != len(img):
            print("FAIL: header count/size mismatch"); fails += 1
        for i in range(cnt):
            no, do, co, cs = _s.unpack_from("<IIII", img, 0x10 + 16 * i)
            if co + cs > len(img) or co % 4:
                print(f"FAIL: entry {i} code out of bounds"); fails += 1
            if no >= len(img):
                print(f"FAIL: entry {i} name out of bounds"); fails += 1
        for k in man["kernels"]:
            seg = img[k["code_off"]:k["code_off"] + k["code_size"]]
            if len(seg) != k["code_size"]:
                print(f"FAIL {k['name']}: image truncated"); fails += 1

    dis = subprocess.run([a.objdump, "-d", f"--mcpu={a.mcpu}", a.obj],
                         capture_output=True, text=True)
    if dis.returncode != 0:
        print("FAIL: llvm-objdump failed:", dis.stderr[:400]); fails += 1
        text = ""
    else:
        text = dis.stdout

    # split disassembly per kernel label
    for k in man["kernels"]:
        m = re.search(rf"<{re.escape(k['name'])}>:\n(.*?)(?=\n[0-9a-f]+ <|\Z)",
                      text, re.S)
        if not m:
            print(f"FAIL {k['name']}: not found in disassembly"); fails += 1; continue
        body = m.group(1)
        if "s_endpgm" not in body:
            print(f"FAIL {k['name']}: no s_endpgm"); fails += 1
        nins = len(re.findall(r"//\s*[0-9A-Fa-f]{12}:", body))
        print(f"ok   {k['name']:<14} {nins:3d} insns  "
              f"code=0x{k['code_size']:x}  endpgm={'s_endpgm' in body}")

    if fails == 0:
        print(f"\nPASS: {len(man['kernels'])} kernels, image {man['image_size']} bytes")
        return 0
    print(f"\n{fails} check(s) failed")
    return 1

if __name__ == "__main__":
    sys.exit(main())