#!/usr/bin/env python3
"""Driver-free GC register dump for the BC-250 (gfx1013, PCI 1002:13fe).

Reads BAR0 through /sys/bus/pci/devices/<dev>/resource0, so it works with no
amdgpu driver bound. That is the point: booted with the driver blacklisted, this
records the state the VBIOS leaves behind, which is exactly what the bare-metal
bring-up inherits. Compare it against the sequence in
drivers/amd_gfx1013/amd_rlc.asm before blaming the code.

Offsets are absolute dwords (base_address[segment] + mmOFFSET). The same numbers
live in drivers/amd_gfx1013/{amd_regs.inc,amd_rlc.asm,amd_vm.asm}; tests/
reg_offsets.py checks those defines against gc_10_1_0_offset.h.

usage: pci_regdump.py [--dev 0000:01:00.0] [--json path]
"""
import argparse
import glob
import json
import mmap
import os
import struct
import sys

# amdgpu maps rmmio from pci_resource_start(pdev, 5) for asic >= CHIP_BONAIRE
# (amdgpu_device.c). BAR0 is the framebuffer aperture: reading registers there
# returns VRAM, which is how the bring-up was silently writing into nothing.
BAR = 5
GC0 = 0x1260      # GC base_address[0]
GC1 = 0xA000      # GC base_address[1]
THM0 = 0x16600    # THM base
MP0 = 0x16000     # MP0 (SMU/PSP mailbox) base; C2PMSG offsets from mp_11_0_offset.h

# (name, absolute dword offset, [(field, mask), ...])
REGS = [
    ("GRBM_STATUS",                  GC0 + 0x0DA4, [("CP_BUSY", 1 << 29, 29), ("GUI_ACTIVE", 1 << 31, 31)]),
    ("GRBM_STATUS2",                 GC0 + 0x0DA2, []),
    ("CC_GC_SHADER_ARRAY_CONFIG",    GC0 + 0x100F, [("inactive_wgp", 0xFFFF0000, 16)]),
    ("GC_USER_SHADER_ARRAY_CONFIG",  GC0 + 0x1010, [("inactive_wgp", 0xFFFF0000, 16)]),
    ("SPI_PG_ENABLE_STATIC_WGP_MASK", GC0 + 0x1277, [("wgp", 0x1F, 0)]),
    ("GB_ADDR_CONFIG",               GC0 + 0x13DE, []),
    ("CP_STAT",                      GC0 + 0x0F40, []),
    ("CP_ME_CNTL",                   GC0 + 0x0F56, [("ME_HALT", 1 << 28, 28), ("PFP_HALT", 1 << 26, 26),
                                                     ("CE_HALT", 1 << 24, 24)]),
    ("CP_MEC_CNTL",                  GC0 + 0x0E2D, []),
    ("CP_MAX_CONTEXT",               GC0 + 0x1E4E, []),
    ("CP_DEVICE_ID",                 GC0 + 0x1DEB, []),
    ("CP_HQD_ACTIVE",                GC0 + 0x1FAB, []),
    ("CP_HQD_VMID",                  GC0 + 0x1FAC, []),
    ("CP_HQD_PQ_BASE",               GC0 + 0x1FB1, []),
    ("CP_HQD_PQ_RPTR",               GC0 + 0x1FB3, []),
    ("CP_HQD_PQ_DOORBELL_CONTROL",   GC0 + 0x1FB8, []),
    ("CP_HQD_PQ_CONTROL",            GC0 + 0x1FBA, []),
    ("CP_HQD_EOP_BASE_ADDR",         GC0 + 0x1FCE, []),
    ("CP_HQD_EOP_CONTROL",           GC0 + 0x1FD0, []),
    ("CP_HQD_PQ_WPTR_LO",            GC0 + 0x1FDF, []),
    ("CP_HQD_PQ_WPTR_HI",            GC0 + 0x1FE0, []),
    ("CP_PQ_WPTR_POLL_CNTL",         GC0 + 0x1E23, [("PERIOD", 0xFF, 0), ("POLL_ACTIVE", 1 << 30, 30), ("EN", 1 << 31, 31)]),
    ("CP_PQ_STATUS",                 GC0 + 0x1E58, [("DOORBELL_UPDATED", 1, 0), ("DOORBELL_ENABLE", 1 << 1, 1)]),
    ("CP_HQD_ERROR",                 GC0 + 0x1FDC, []),
    ("CP_HQD_DEQUEUE_REQUEST",       GC0 + 0x1FC1, []),
    ("CP_HQD_EOP_RPTR",              GC0 + 0x1FD1, [("INIT_FETCHER", 1 << 31, 31)]),
    ("GCVM_CONTEXT0_CNTL",           GC0 + 0x1620, [("enable", 1, 0), ("depth", 0x6, 1)]),
    ("GCVM_CONTEXT0_PT_LO32",        GC0 + 0x168B, []),
    ("GCVM_INVALIDATE_ENG0_REQ",     GC0 + 0x1643, []),
    ("GCVM_INVALIDATE_ENG0_ACK",     GC0 + 0x1655, []),
    ("GRBM_GFX_INDEX",               GC1 + 0x2200, []),
    ("RLC_CNTL",                     GC1 + 0x4C00, [("RLC_ENABLE_F32", 1, 0)]),
    ("RLC_PG_CNTL",                  GC1 + 0x4C43, [("no_smu_handshake", 1 << 23, 23)]),
    ("RLC_CGCG_CGLS_CTRL",           GC1 + 0x4C49, []),
    ("RLC_PG_ALWAYS_ON_WGP_MASK",    GC1 + 0x4C53, []),
    ("RLC_SPM_MC_CNTL",              GC1 + 0x4C71, [("spm_vmid", 0xF, 0)]),
    ("RLC_GPM_STAT",                 GC1 + 0x4E6E, []),
    ("RLC_RLCS_BOOTLOAD_STATUS",     GC1 + 0x4E8D, [("bootload_complete", 1 << 31, 31)]),
    ("RLC_CSIB_ADDR_LO",             GC1 + 0x4CA2, []),
    ("RLC_CSIB_ADDR_HI",             GC1 + 0x4CA3, []),
    ("RLC_CSIB_LENGTH",              GC1 + 0x4CA4, []),
    ("RLC_GPM_UCODE_ADDR",           GC1 + 0x5B61, []),
    ("RLC_GPM_UCODE_DATA",           GC1 + 0x5B62, []),
    ("THM_TCON_CUR_TMP",             THM0 + 0x0000, [("temp_c_x8", 0x7FF << 21, 21)]),
    ("MP0_SMN_C2PMSG_64",            MP0 + 0x0080, [("tos_ready", 1 << 31, 31), ("status", 0xFFFF, 0)]),
    ("MP0_SMN_C2PMSG_67",            MP0 + 0x0083, []),
    ("MP0_SMN_C2PMSG_69",            MP0 + 0x0085, []),
    ("MP0_SMN_C2PMSG_70",            MP0 + 0x0086, []),
    ("MP0_SMN_C2PMSG_71",            MP0 + 0x0087, []),
    ("MP0_SMN_C2PMSG_35",            MP0 + 0x0063, [("bl_ready", 1 << 31, 31)]),
    ("MP0_SMN_C2PMSG_36",            MP0 + 0x0064, []),
    ("MP0_SMN_C2PMSG_81",            MP0 + 0x0091, [("sos_alive", 0xFFFFFFFF, 0)]),
]


def find_device(want):
    ids = {"0x13fe", "0x13ff", "0x13fd"}
    for dev in sorted(glob.glob("/sys/bus/pci/devices/*")):
        if want and os.path.basename(dev) != want:
            continue
        try:
            vendor = open(os.path.join(dev, "vendor")).read().strip()
            device = open(os.path.join(dev, "device")).read().strip()
        except OSError:
            continue
        if vendor == "0x1002" and device in ids:
            return dev
    return None


def pci_config(dev):
    raw = os.read(os.open(os.path.join(dev, "config"), os.O_RDONLY), 64)
    command, = struct.unpack_from("<H", raw, 4)
    bar0, = struct.unpack_from("<I", raw, 0x10)
    return {
        "vendor_device": "%04x:%04x" % struct.unpack_from("<HH", raw, 0),
        "command": command,
        "memory_decode": bool(command & 0x2),
        "bus_master": bool(command & 0x4),
        "bar0": bar0 & 0xFFFFFFF0,
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dev", help="PCI address, e.g. 0000:01:00.0")
    ap.add_argument("--json")
    args = ap.parse_args()

    dev = find_device(args.dev)
    if dev is None:
        sys.exit("no BC-250 GPU (1002:13fe) found; is it hidden by a driver?")
    if os.geteuid() != 0:
        sys.exit("run as root: BAR0 is read through resource0")

    cfg = pci_config(dev)
    print(f"device    {os.path.basename(dev)}  {cfg['vendor_device']}")
    print(f"bar0      0x{cfg['bar0']:08x}  memory_decode={cfg['memory_decode']} "
          f"bus_master={cfg['bus_master']} command=0x{cfg['command']:04x}")
    if not cfg["memory_decode"]:
        print(f"  WARNING: memory decoding off - `setpci -s {dev[-12:]} COMMAND=0x2`")

    path = os.path.join(dev, f"resource{BAR}")
    with open(path, "rb") as fh:
        size = os.fstat(fh.fileno()).st_size
        if size == 0:
            sys.exit("resource0 is empty: BAR0 is not assigned")
        print(f"resource0 {size} bytes")
        # mmap is the fast path but the sysfs resource mapping refuses odd
        # lengths on some kernels; pread on the same file always works.
        try:
            bar = mmap.mmap(fh.fileno(), size, mmap.MAP_SHARED, mmap.PROT_READ)
            read = lambda off: struct.unpack_from("<I", bar, off)[0]
        except OSError:
            bar = None
            read = lambda off: struct.unpack("<I", os.pread(fh.fileno(), 4, off))[0]
        rows = []
        print()
        print(f"{'register':32} {'dword':>7}  {'value':>10}  fields")
        for name, off, fields in REGS:
            byte = off * 4
            if byte + 4 > size:
                print(f"{name:32} 0x{off:05x}   <beyond BAR0>")
                rows.append([name, off, None, {}])
                continue
            value = read(byte)
            dec = {label: (value & mask) >> shift
                   for label, mask, shift in fields}
            if name == "THM_TCON_CUR_TMP":
                dec = {"temp_C": f"{dec['temp_c_x8'] / 8:.2f}"}
            shown = " ".join(f"{k}={v}" for k, v in dec.items())
            print(f"{name:32} 0x{off:05x}  0x{value:08x}  {shown}")
            rows.append([name, off, value, dec])

    print()
    print("reading")
    vals = {n: v for n, _, v, _ in rows}
    rlc_cntl = vals.get("RLC_CNTL")
    pg_cntl = vals.get("RLC_PG_CNTL")
    print(f"  RLC enabled by firmware?      "
          f"{'yes' if rlc_cntl is not None and rlc_cntl & 1 else 'no'}")
    print(f"  RLC_PG_CNTL[23] (no SMU hs)?  "
          f"{'set' if pg_cntl is not None and pg_cntl & (1 << 23) else 'clear'}")
    print(f"  CP_STAT idle?                 {'yes' if vals.get('CP_STAT') == 0 else 'no'}")

    if args.json:
        json.dump({"device": os.path.basename(dev), "config": cfg,
                   "registers": [{"name": n, "dword": o, "value": v,
                                  "fields": d} for n, o, v, d in rows]},
                  open(args.json, "w"), indent=2)
        print(f"\nwrote {args.json}")


if __name__ == "__main__":
    main()
