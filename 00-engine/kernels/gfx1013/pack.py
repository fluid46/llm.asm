#!/usr/bin/env python3
"""pack.py — turn an amdhsa code object into a flat, bare-metal-loadable image.

The LLVM AMDGPU assembler/linker emits an ELF with the kernel code in .text and
one 64-byte amdhsa_kernel_descriptor per kernel in .rodata (symbol "<name>.kd").
The bare-metal AMD HAL does not load ELF: it copies one flat image into
GPU-visible memory and dispatches with an HSA AQL packet whose kernel_object is
`image_va + <name>.kd offset`.

This script builds that flat image (sections placed at their ELF vaddrs, so each
descriptor's signed entry_byte_offset stays correct) plus a manifest.

Outputs (into --outdir):
  kernels_gfx1013.img   flat load image (place at a 4 KiB-aligned GPU VA)
  kernels_gfx1013.inc   NASM constants: per-kernel descriptor/code offsets+sizes
  kernels_gfx1013.json  machine-readable manifest (tooling / tests)

Usage: pack.py --in build/kernels_gfx1013.hsaco --outdir build [--dump]
"""
import argparse, json, os, struct, sys

EM_AMDGPU = 224
SHT_SYMTAB = 2
STT_OBJECT = 1
STT_FUNC = 2


def parse_elf(buf):
    if buf[:4] != b"\x7fELF" or buf[4] != 2 or buf[5] != 1:
        raise SystemExit("pack: not a 64-bit little-endian ELF")
    e_shoff, = struct.unpack_from("<Q", buf, 0x28)
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", buf, 0x3A)
    secs = []
    for i in range(e_shnum):
        off = e_shoff + i * e_shentsize
        name, typ, flags, addr, offset, size, link, info, align, entsize = \
            struct.unpack_from("<IIQQQQIIQQ", buf, off)
        secs.append(dict(name=name, type=typ, flags=flags, addr=addr,
                         offset=offset, size=size, link=link, info=info,
                         align=align, entsize=entsize))
    shstr = secs[e_shstrndx]
    strtab = buf[shstr["offset"]:shstr["offset"] + shstr["size"]]
    for s in secs:
        n = s["name"]
        s["name"] = strtab[n:strtab.index(b"\0", n)].decode()
    return secs


def parse_syms(buf, secs):
    symtab = next((s for s in secs if s["type"] == SHT_SYMTAB), None)
    if not symtab:
        raise SystemExit("pack: no .symtab")
    strsec = secs[symtab["link"]]
    strtab = buf[strsec["offset"]:strsec["offset"] + strsec["size"]]
    out = []
    n = symtab["size"] // symtab["entsize"]
    for i in range(n):
        off = symtab["offset"] + i * symtab["entsize"]
        st_name, st_info, st_other, st_shndx, st_value, st_size = \
            struct.unpack_from("<IBBHQQ", buf, off)
        name = strtab[st_name:strtab.index(b"\0", st_name)].decode()
        out.append(dict(name=name, info=st_info, type=st_info & 0xF,
                        shndx=st_shndx, value=st_value, size=st_size))
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--in", dest="inp", required=True)
    ap.add_argument("--outdir", default="build")
    ap.add_argument("--dump", action="store_true")
    a = ap.parse_args()

    buf = open(a.inp, "rb").read()
    secs = parse_elf(buf)
    syms = parse_syms(buf, secs)

    text = next((s for s in secs if s["name"] == ".text"), None)
    rodata = next((s for s in secs if s["name"] == ".rodata"), None)
    if not text or not rodata:
        raise SystemExit("pack: missing .text/.rodata")

    # flat image: every alloc PROGBITS section placed at its vaddr
    alloc = [s for s in secs if s["name"] in (".text", ".rodata")
             and s["type"] == 1]  # SHT_PROGBITS
    img_size = max(s["addr"] + s["size"] for s in alloc)
    img = bytearray(img_size)
    for s in alloc:
        img[s["addr"]:s["addr"] + s["size"]] = buf[s["offset"]:s["offset"] + s["size"]]

    descs = [s for s in syms if s["name"].endswith(".kd") and s["type"] == STT_OBJECT]
    funcs = {s["name"]: s for s in syms if s["type"] == STT_FUNC}
    if not descs:
        raise SystemExit("pack: no <kernel>.kd descriptors")

    manifest = []
    for d in sorted(descs, key=lambda s: s["value"]):
        kname = d["name"][:-3]
        fn = funcs.get(kname)
        if not fn:
            raise SystemExit(f"pack: no code symbol for {kname}")
        gs, ps, ks, r0 = struct.unpack_from("<IIII", img, d["value"])
        entry, = struct.unpack_from("<q", img, d["value"] + 0x10)
        rsrc3, rsrc1, rsrc2 = struct.unpack_from("<III", img, d["value"] + 0x2C)
        props, = struct.unpack_from("<H", img, d["value"] + 0x38)
        want = fn["value"] - d["value"]
        if entry != want:
            raise SystemExit(
                f"pack: {kname} entry offset {entry:#x} != code-desc {want:#x}")
        manifest.append(dict(
            name=kname,
            desc_off=d["value"], desc_size=d["size"],
            code_off=fn["value"], code_size=fn["size"],
            entry_off=entry,
            kernarg_size=ks, lds_size=gs, private_size=ps,
            rsrc3=rsrc3, rsrc1=rsrc1, rsrc2=rsrc2, props=props,
        ))

    # --- prepend a self-describing header so the bare-metal loader can find
    # kernel descriptors at runtime without build-time coupling.
    #   0x00 magic 'GFXK' | 0x04 version=1 | 0x08 count | 0x0c total_size
    #   0x10 entries[count]: name_off, desc_off, code_off, code_size
    #   then NUL-terminated names; the original image follows at HEADER_ALIGN.
    HEADER_ALIGN = 4096
    nameblob = bytearray()
    name_offs = []
    for m in manifest:
        name_offs.append(len(nameblob))
        nameblob += m["name"].encode() + b"\0"
    hdr_len = 0x10 + 16 * len(manifest) + len(nameblob)
    pad = (-hdr_len) % HEADER_ALIGN
    data_start = hdr_len + pad
    hdr = bytearray(data_start)
    struct.pack_into("<IIII", hdr, 0, 0x4b584647, 1, len(manifest),
                     data_start + len(img))
    for i, m in enumerate(manifest):
        struct.pack_into("<IIII", hdr, 0x10 + 16 * i,
                         0x10 + 16 * len(manifest) + name_offs[i],
                         data_start + m["desc_off"],
                         data_start + m["code_off"],
                         m["code_size"])
    hdr[0x10 + 16 * len(manifest):0x10 + 16 * len(manifest) + len(nameblob)] = nameblob
    img = bytes(hdr) + bytes(img)

    os.makedirs(a.outdir, exist_ok=True)
    img_path = os.path.join(a.outdir, "kernels_gfx1013.img")
    open(img_path, "wb").write(img)

    inc = ["; AUTO-GENERATED by kernels/gfx1013/pack.py - do not edit",
           "%%define GFX1013_KERNEL_IMAGE_SIZE %d" % len(img),
           "%%define GFX1013_KERNEL_DATA_START %d" % data_start,
           "%%define GFX1013_KERNEL_COUNT %d" % len(manifest), ""]
    for m in manifest:
        u = m["name"].upper()
        inc.append("%%define %s_DESC_OFF 0x%x" % (u, data_start + m["desc_off"]))
        inc.append("%%define %s_CODE_OFF 0x%x" % (u, data_start + m["code_off"]))
        inc.append("%%define %s_CODE_LEN 0x%x" % (u, m["code_size"]))
    open(os.path.join(a.outdir, "kernels_gfx1013.inc"), "w").write("\n".join(inc) + "\n")
    for m in manifest:
        m["desc_off"] += data_start
        m["code_off"] += data_start
    json.dump(dict(image_size=len(img), data_start=data_start, kernels=manifest),
              open(os.path.join(a.outdir, "kernels_gfx1013.json"), "w"), indent=2)

    if a.dump:
        print(f"image {len(img)} bytes (data @0x{data_start:x}), {len(manifest)} kernels -> {img_path}")
        for m in manifest:
            print(f"  {m['name']:<14} desc=0x{m['desc_off']:04x} "
                  f"code=0x{m['code_off']:04x}+0x{m['code_size']:x} "
                  f"lds={m['lds_size']} kernarg={m['kernarg_size']} "
                  f"rsrc1=0x{m['rsrc1']:08x} rsrc2=0x{m['rsrc2']:08x}")


if __name__ == "__main__":
    main()