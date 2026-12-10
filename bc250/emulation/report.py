#!/usr/bin/env python3
"""report.py - diff the bare-metal driver's register values against the working GPU.

The Linux kernel on the test board runs a fully initialised gfx1013 with a live
hardware queue. `read_live.py` captures that state with umr (read-only, so it
cannot wedge anything). This script decodes the committed snapshots and prints a
verdict per register, so a disagreement between our driver and the reference shows
up as a line of text instead of a hardware debug cycle.

Field shifts/masks come from the real AMD header (`gc_10_1_0_sh_mask.h`), the same
source `tests/reg_offsets.py` validates our register defines against - no
hand-transcribed bit tables.

Usage:
    python3 report.py                       # both committed snapshots, merged
    python3 report.py --fields CP_HQD_PQ_CONTROL
    python3 report.py --check-hqd-map       # does our capture cover the window?
"""
import argparse
import os
import re
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
# The two committed captures cover different blocks: the 2026-12-08 one has the
# PSP mailbox, RLC/CSB and THM; the 2026-12-10 one has the per-queue HQD window.
# Later files win when both have a register.
DEFAULT_SNAPSHOTS = [
    os.path.join(HERE, "live-2026-12-08-postinit.tsv"),
    os.path.join(HERE, "live-2026-12-10.tsv"),
]
PENDING = os.path.join(HERE, "PENDING-CAPTURE.txt")
KERNEL_REFS = os.path.expanduser("~/dev/bc250-community/kernel_refs")
MASK_HEADER = os.path.join(KERNEL_REFS, "gc_10_1_0_sh_mask.h")
OFFSET_HEADER = os.path.join(KERNEL_REFS, "gc_10_1_0_offset.h")

# What the bare-metal driver programs, with the reference value it must equal.
# Only *stable* values belong here: things that depend on how far the kernel got
# with its own bring-up (invalidate ACK bits, CSB address, GRBM_STATUS) are in
# KNOWN_DIFFS instead, because they are history, not truth.
EXPECT = {
    # Measured on the working GPU with a live MEC queue (2026-12-10). These are the
    # values our MQD builder must reproduce; they were derived by hand once and are
    # checked automatically from here on.
    "CP_HQD_IB_CONTROL": {
        "value": 0x00300000,
        "why": "3 << MIN_IB_AVAIL_SIZE(20), kfd_mqd_v10.c update_mqd",
    },
    "CP_HQD_EOP_CONTROL": {
        "value": 0x00000008,
        "why": "min(0xA, ffs(eop_dwords)-2) = 8 for a 2 KiB EOP ring",
    },
    "CP_HQD_PERSISTENT_STATE": {
        "value": 0x0BE05301,
        "why": "PRELOAD_REQ | PRELOAD_SIZE=0x53 | the six QOS/switch bits (\\LLMQOS)",
    },
    "CP_HQD_VMID": {
        "value": 0x00000000,
        "why": "our queue runs in vmid 0, as the reference KIQ does",
    },
    "GCVM_CONTEXT0_CNTL": {
        "value": 0x007FFE01,
        "why": "ENABLE_CONTEXT, depth 0, every protection fault (gfxhub_v2_1)",
    },
    "GRBM_CNTL": {
        "value": 0x000000FF,
        "why": "READ_TIMEOUT=0xff (gfx_v10_0_constants_init)",
    },
    "SH_MEM_CONFIG": {
        "value": 0x0000C00C,
        "why": "DEFAULT_SH_MEM_CONFIG; confirmed at vmid 0 and 1",
    },
    "SH_MEM_BASES": {
        "value": 0x00000000,
        "why": "constants_init writes it only for vmid != 0, so vmid 0 stays 0",
    },
    "RLC_CNTL": {"field": ("RLC_ENABLE_F32", 1), "why": "RLC running"},
    "RLC_GPM_STAT": {"field": ("RLC_EXEC_ROM_CODE", 0), "why": "loaded ucode, not ROM"},
    "RLC_CGCG_CGLS_CTRL": {"value": 0x0, "why": "clock gating off before rlc_start"},
    "RLC_SPM_MC_CNTL": {"value": 0xF, "why": "SPM vmid 15 (unmapped)"},
    "CP_STAT": {"value": 0x0, "why": "CP idle after enable"},
    "CP_ME_CNTL": {"value": 0x0, "why": "ME/PFP/CE unhalted"},
    "CP_MEC_CNTL": {"value": 0x0, "why": "MEC unhalted, no pipe resets"},
    "CP_MAX_CONTEXT": {"value": 0x7, "why": "n-1 for 8 contexts (firmware set it)"},
    "CP_DEVICE_ID": {"value": 0x1, "why": "amd_cp_set_max_context"},
    "CP_HQD_ACTIVE": {"value": 0x1, "why": "queue active"},
    "CP_HQD_VMID": {"value": 0x0, "why": "the KIQ runs on vmid 0"},
    "CP_HQD_QUANTUM": {"value": 0x111, "why": "EN|SCALE|DURATION"},
    "CP_HQD_IB_CONTROL": {"value": 0x00300000, "why": "MIN_IB_AVAIL_SIZE=3"},
    "CP_MQD_CONTROL": {"value": 0x100, "why": "PRIV_STATE=1"},
    "CP_HQD_EOP_CONTROL": {"value": 0x8, "why": "EOP_SIZE for a 2048-byte ring"},
}

# Known, explained deviations from the reference. Anything not listed here and not
# matching EXPECT is worth investigating.
KNOWN_DIFFS = {
    "RLC_PG_CNTL": "we set [23] (no SMU handshake) before rlc_start and leave it; "
                   "the kernel boots with GFXOFF possible so its final value is 0. "
                   "This board has no SMU IP block, so [23]=1 is deliberate",
    "RLC_CSIB_ADDR_LO": "clear-state buffer address is a kernel allocation; we do "
                        "not program CSB at all (the RLC runs without it)",
    "RLC_CSIB_ADDR_HI": "as above",
    "RLC_CSIB_LENGTH": "as above (0x3b5 is the kernel's CSB size for this part)",
    "GCVM_INVALIDATE_ENG0_REQ": "PER_VMID_INVALIDATE_REQ holds the vmid of the last "
                                "flush the kernel issued, not ours; the pattern to "
                                "copy is 0x00f80000 | (1 << vmid)",
    "GCVM_INVALIDATE_ENG0_ACK": "per-VMID and sticky: the live bits belong to "
                                "earlier flushes (REQ says vmid 6, ACK says vmid 5). "
                                "Wait on ack & (1 << vmid), never on the whole register",
    "GCVM_CONTEXT0_PAGE_TABLE_BASE_ADDR_LO32":
        "the reference has bit 0 set (PTE VALID, amdgpu_gmc_pd_addr); we now write it",
    "CP_HQD_PQ_DOORBELL_CONTROL":
        "the kernel queue has DOORBELL_EN=1 | offset 6 (index 3, 24 B); our MQD "
        "builds offset 0 with \\LLMDOORBELL off and index 1 (8 B) with it on, and "
        "hqd_load forces DOORBELL_EN=1 either way. set_wptr_compute proves a MEC "
        "queue needs a doorbell - see reference/submit-path.md",
    "CP_HQD_PQ_CONTROL": "the live queue is the PM4 KIQ ring (KMD_QUEUE/PRIV_STATE, "
                         "no NO_UPDATE_RPTR/SLOT_BASED_WPTR/QUEUE_FULL_EN). "
                         "RPTR_BLOCK_SIZE differs (9 here, 5 in ours) because this "
                         "is a kernel PM4 ring: gfx_v10_0.c uses "
                         "order_base_2(page/4)-1 while kfd_mqd_v10.c uses 5 for AQL "
                         "user queues. We build an AQL queue, so 5 is correct",
    "CP_HQD_PERSISTENT_STATE": "we set PRELOAD_REQ | PRELOAD_SIZE=0x53; the kernel "
                               "queue also has every QoS switch bit",
    "CP_HQD_AQL_CONTROL": "0 for the PM4 KIQ ring; an AQL queue sets CONTROL0_EN | "
                          "CONTROL0=1 - (S) only, no live AQL queue exists here",
    "CC_GC_SHADER_ARRAY_CONFIG": "cold our image reads 0xfff80000 (the fuse, 24 CU) "
                                 "and the live GPU reads 0xffe00000 (40 CU); nothing "
                                 "in stock amdgpu writes it, so the writer is "
                                 "unidentified - see linux-ground-truth/cu-masks.md",
    "SH_MEM_BASES[vmid1]": "0x20001000 is derived from the GMC apertures the kernel "
                           "chose; informational, not a value we can match",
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


def load_snapshots(paths):
    """Merge snapshots. Later files win; the source of every value is kept."""
    regs, origin, order = {}, {}, []
    for path in paths:
        if not os.path.exists(path):
            print(f"note: no snapshot at {path}")
            continue
        for line in open(path):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            name, _, val = line.partition("\t")
            if val in ("", "NA"):
                continue
            if name not in regs:
                order.append(name)
            regs[name] = int(val, 16)
            origin[name] = os.path.basename(path)
    return regs, order, origin


def check_hqd_map(hqd_names):
    """Verify read_live.py's HQD list against the header.

    The 56-dword window is the one place where a single missing or duplicated name
    silently shifts an entire capture by 4 bytes - the same class of bug that had
    every MQD offset low. So: the list must map onto consecutive dwords from
    CP_MQD_BASE_ADDR to CP_HQD_PQ_WPTR_HI, allowing exactly one unnamed hole
    (0x1fb9).
    """
    if not os.path.exists(OFFSET_HEADER):
        print(f"skipped: no register header at {OFFSET_HEADER}")
        return 0
    src = open(OFFSET_HEADER).read()
    off = {m.group(1): int(m.group(2), 16)
           for m in re.finditer(r"#define mm(\w+)\s+(0x[0-9a-fA-F]+)", src)}
    if "CP_MQD_BASE_ADDR" not in off or "CP_HQD_PQ_WPTR_HI" not in off:
        print("skipped: header has no CP HQD window")
        return 0
    first, last = off["CP_MQD_BASE_ADDR"], off["CP_HQD_PQ_WPTR_HI"]
    seen, bad = set(), []
    for name in hqd_names:
        if name not in off:
            bad.append(f"{name}: not in the header")
            continue
        if not first <= off[name] <= last:
            bad.append(f"{name}: 0x{off[name]:04x} outside the window")
            continue
        if off[name] in seen:
            bad.append(f"{name}: duplicate offset 0x{off[name]:04x}")
        seen.add(off[name])
    holes = [o for o in range(first, last + 1) if o not in seen]
    if holes != [0x1fb9]:
        bad.append("holes in the capture: " + ", ".join(f"0x{h:04x}" for h in holes))
    if bad:
        print("FAIL: the HQD capture list does not cover the window cleanly")
        for b in bad:
            print(f"  {b}")
        return 1
    print(f"ok: {len(hqd_names)} HQD names cover dwords 0x{first:04x}..0x{last:04x} "
          f"({last - first + 1} dwords, one reserved hole at 0x1fb9)")
    return 0


def pending_capture(regs):
    """Registers we know matter but have no live value for. A line whose register
    has since been captured is skipped, so the file cannot go stale silently."""
    if not os.path.exists(PENDING):
        return []
    out = []
    for line in open(PENDING):
        line = line.strip()
        if not line or line.startswith("#"):
            continue
        name = line.split("\t")[0].split()[0]
        if name in regs or name + "[vmid1]" in regs:
            continue
        out.append(line)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("snapshot", nargs="*", default=None,
                    help="snapshot .tsv files (default: both committed ones)")
    ap.add_argument("--mask-header", default=MASK_HEADER)
    ap.add_argument("--offset-header", default=OFFSET_HEADER)
    ap.add_argument("--fields", help="decode just this register")
    ap.add_argument("--check-hqd-map", action="store_true",
                    help="validate read_live.py's HQD register list")
    a = ap.parse_args()

    if a.check_hqd_map:
        sys.path.insert(0, HERE)
        from read_live import HQD  # noqa: E402  (same list the capture uses)
        return check_hqd_map(HQD)

    fields = load_fields(a.mask_header)
    if not fields:
        print(f"note: no mask header at {a.mask_header}; decoding disabled")

    snapshots = a.snapshot if a.snapshot else DEFAULT_SNAPSHOTS
    regs, order, origin = load_snapshots(snapshots)
    if not regs:
        sys.exit("no snapshot data")

    if a.fields:
        v = regs.get(a.fields)
        if v is None:
            sys.exit(f"{a.fields} not in the snapshots")
        print(f"{a.fields} = {v:#010x}  ({origin[a.fields]})")
        for n, val in decode(fields, a.fields, v):
            print(f"  {n:32s} = {val}")
        return 0

    print(f"== decoded reference state ({', '.join(os.path.basename(p) for p in snapshots)})")
    for name in order:
        v = regs[name]
        tag = "  <== checked" if name in EXPECT else ""
        print(f"\n{name} = {v:#010x}{tag}   [{origin[name]}]")
        for n, val in decode(fields, name, v):
            print(f"    {n:32s} = {val}")
        exp = EXPECT.get(name)
        if not exp:
            continue
        if "value" in exp:
            ok = "MATCH" if v == exp["value"] else "DIFF"
        else:
            fname, want = exp["field"]
            got = dict(decode(fields, name, v)).get(fname)
            ok = "MATCH" if got == want else f"DIFF (want {fname}={want}, got {got})"
        print(f"    -> {ok}: {exp['why']}")

    print("\n== known, explained deviations from the reference")
    for name, why in KNOWN_DIFFS.items():
        if name in regs:
            print(f"  {name}: {why}")

    missing = pending_capture(regs)
    if missing:
        print(f"\n== known registers with no live value yet ({len(missing)})")
        for line in missing:
            print(f"  {line}")

    bad = []
    for name, exp in EXPECT.items():
        if name not in regs or "value" not in exp:
            continue
        if regs[name] != exp["value"]:
            bad.append(f"{name}: reference {regs[name]:#010x} != expected "
                       f"{exp['value']:#010x}")
    print("\n== direct value mismatches against EXPECT")
    if bad:
        for b in bad:
            print(f"  {b}")
        return 1
    print("  none")
    return 0


if __name__ == "__main__":
    sys.exit(main())
