#!/usr/bin/env python3
"""report.py - diff the bare-metal driver's register values against the working GPU.

The Linux kernel on the test board runs a fully initialised gfx1013 with a live
hardware queue. `read_live.py` captures that state with umr (read-only, so it
cannot wedge anything). This script decodes both sides and prints a verdict per
field, so a disagreement between our driver and the reference shows up as a line
of text instead of a hardware debug cycle.

Field shifts/masks come from the real AMD header (`gc_10_1_0_sh_mask.h`), the
same source `tests/reg_offsets.py` validates our register defines against - no
hand-transcribed bit tables.

Usage:
    python3 report.py [snapshot.tsv]
    python3 report.py --fields CP_HQD_PQ_CONTROL      # decode one register
"""
import argparse
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
DEFAULT_SNAPSHOT = os.path.join(HERE, "live-2026-12-10.tsv")
DEFAULT_MASK_HEADER = os.path.expanduser(
    "~/dev/bc250-community/kernel_refs/gc_10_1_0_sh_mask.h")

# What the bare-metal driver programs, and why. `None` means "must equal the
# reference"; a tuple means "differs from the reference on purpose".
EXPECT = {
    "GCVM_CONTEXT0_CNTL": {
        "value": 0x007FFE01,
        "why": "amdgpu-postinit.json + live read; ENABLE + all protection faults",
    },
    "GRBM_CNTL": {
        "value": 0x000000FF,
        "why": "READ_TIMEOUT=0xff, gfx_v10_0_constants_init",
    },
    "SH_MEM_CONFIG": {
        "value": 0x0000C00C,
        "why": "DEFAULT_SH_MEM_CONFIG (gfx_v10_0.c); confirmed at vmid 0 and 1",
    },
    "RLC_CNTL": {"field": ("RLC_ENABLE_F32", 1), "why": "RLC running"},
    "RLC_GPM_STAT": {"field": ("RLC_EXEC_ROM_CODE", 0), "why": "ucode, not ROM"},
    "CP_HQD_QUANTUM": {"value": 0x111, "why": "KFD QUANTUM_EN|SCALE|DURATION"},
    "CP_HQD_IB_CONTROL": {"value": 0x00300000,
                          "why": "MIN_IB_AVAIL_SIZE=3 (KFD update_mqd)"},
    "CP_MQD_CONTROL": {"value": 0x100, "why": "PRIV_STATE=1"},
    "CP_HQD_EOP_CONTROL": {"value": 0x8, "why": "EOP_SIZE=8 for a 2048-byte ring"},
    "CP_HQD_ACTIVE": {"value": 0x1, "why": "queue active"},
    "CP_HQD_VMID": {"value": 0x0, "why": "dispatch on vmid 0"},
    "CP_MEC_CNTL": {"value": 0x0, "why": "MEC unhalted (amd_cp_enable)"},
    "CP_MAX_CONTEXT": {"value": 0x7, "why": "n-1 for 8 contexts"},
    "CP_DEVICE_ID": {"value": 0x1, "why": "amd_cp_set_max_context"},
    "RLC_SPM_MC_CNTL": {"value": 0xF, "why": "SPM vmid 15 (unmapped)"},
    "CP_STAT": {"value": 0x0, "why": "CP idle"},
}

# Known, explained deviations from the reference. Anything not listed here and
# not matching EXPECT is worth investigating.
KNOWN_DIFFS = {
    "SH_MEM_BASES": "driver wrote 0x60006000; amdgpu leaves vmid 0 at 0 and "
                    "derives it per-VM from the GMC apertures (vmid 1 = 0x20001000)",
    "GCVM_CONTEXT0_PAGE_TABLE_BASE_ADDR_LO32":
        "driver wrote PDB & ~0xfff; the reference has bit 0 set (PTE VALID)",
    "CP_HQD_PQ_DOORBELL_CONTROL":
        "driver sets 0 (doorbell-less); the kernel queue has DOORBELL_EN | offset 24",
    "CP_HQD_AQL_CONTROL": "0 for a PM4 ring; the AQL queue sets CONTROL0=1",
    "CP_HQD_PQ_CONTROL": "KIQ is a PM4 ring: KMD_QUEUE/PRIV_STATE set, "
                         "NO_UPDATE_RPTR/SLOT_BASED_WPTR/QUEUE_FULL_EN clear",
    "CP_HQD_PERSISTENT_STATE": "kernel queue adds the WPP/QOS switch bits",
}


def load_fields(header):
    """{REG: [(name, shift, mask), ...]} from the AMD mask header."""
    if not os.path.exists(header):
        return {}
    src = open(header).read()
    shift, mask = {}, {}
    for m in re.finditer(r"#define (\w+)__(\w+)__SHIFT\s+(0x[0-9a-fA-F]+)", src):
        shift[(m.group(1), m.group(2))] = int(m.group(3), 16)
    for m in re.finditer(r"#define (\w+)__(\w+)_MASK\s+(0x[0-9a-fA-F]+)L?", src):
        mask[(m.group(1), m.group(2))] = int(m.group(3), 16)
    out = {}
    for (reg, field), sh in shift.items():
        mk = mask.get((reg, field))
        if mk is None:
            continue
        out.setdefault(reg, []).append((field, sh, mk))
    for reg in out:
        out[reg].sort(key=lambda t: t[1])
    return out


def decode(fields, reg, value):
    out = []
    for name, sh, mk in fields.get(reg, []):
        # Skip whole-register fields: they say nothing.
        if mk >= 0xFFFFFFFF:
            continue
        out.append((name, (value & mk) >> sh))
    return out


def load_snapshot(path):
    regs, order = {}, []
    for line in open(path):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        name, _, val = line.partition("\t")
        if val in ("", "NA"):
            continue
        regs[name] = int(val, 16)
        order.append(name)
    return regs, order


def verdict(name, value):
    exp = EXPECT.get(name)
    if exp is None:
        return None
    if "value" in exp:
        return "MATCH" if value == exp["value"] else "DIFF"
    field, want = exp["field"]
    got = None
    return ("MATCH" if got == want else "DIFF") if got is not None else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("snapshot", nargs="?", default=DEFAULT_SNAPSHOT)
    ap.add_argument("--mask-header", default=DEFAULT_MASK_HEADER)
    ap.add_argument("--fields", help="decode just this register")
    a = ap.parse_args()

    fields = load_fields(a.mask_header)
    if not fields:
        print(f"note: no mask header at {a.mask_header}; decoding disabled")

    regs, order = load_snapshot(a.snapshot)
    if a.fields:
        v = regs.get(a.fields)
        if v is None:
            sys.exit(f"{a.fields} not in {a.snapshot}")
        print(f"{a.fields} = {v:#010x}")
        for n, val in decode(fields, a.fields, v):
            print(f"  {n:32s} = {val}")
        return 0

    print(f"== decoded reference state ({os.path.basename(a.snapshot)})")
    for name in order:
        v = regs[name]
        exp = EXPECT.get(name)
        tag = ""
        if exp:
            tag = "  <== checked"
        print(f"\n{name} = {v:#010x}{tag}")
        for n, val in decode(fields, name, v):
            print(f"    {n:32s} = {val}")
        if exp:
            if "value" in exp:
                ok = "MATCH" if v == exp["value"] else "DIFF"
            else:
                fname, want = exp["field"]
                got = dict(decode(fields, name, v)).get(fname)
                ok = "MATCH" if got == want else f"DIFF (want {fname}={want})"
            print(f"    -> {ok}: {exp['why']}")

    print("\n== known, explained deviations from the reference")
    for name, why in KNOWN_DIFFS.items():
        if name in regs:
            print(f"  {name}: {why}")

    bad = [n for n in EXPECT if n in regs and
           ("value" in EXPECT[n] and regs[n] != EXPECT[n]["value"])]
    print("\n== direct value mismatches against EXPECT")
    if bad:
        for n in bad:
            print(f"  {n}: reference {regs[n]:#010x} != expected "
                  f"{EXPECT[n]['value']:#010x}")
        return 1
    print("  none")
    return 0


if __name__ == "__main__":
    sys.exit(main())
