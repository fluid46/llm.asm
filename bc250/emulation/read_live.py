#!/usr/bin/env python3
"""read_live.py - capture the *working* BC-250 GPU's queue registers with umr.

Runs ON THE BOARD (needs root + umr). Ground truth for the bare-metal driver:
the Linux kernel has a live, correctly-programmed hardware queue on this exact
silicon, so its CP_HQD_* values are the reference the bare-metal MQD builder has
to agree with.

Why this and not /dev/mem: /dev/mem is denied on this board (IO_STRICT_DEVMEM)
and the sysfs BAR resources fail, so umr's kernel-mediated access is the only
way to read real registers. It is also completely safe - we only read.

The CP_HQD_* file is per-queue, selected by GRBM_GFX_CNTL, so every HQD read uses
`umr -sb <me> <pipe> <queue> <vmid>`. ME 1 is the first MEC pipe, which is what
amdgpu's kgd_hqd_load() selects via acquire_queue().

Usage (on the board):
    sudo python3 read_live.py                > snapshot.tsv
    sudo python3 read_live.py --me 1 --pipe 0 --queue 0 --vmid 0
"""
import argparse
import re
import subprocess
import sys

ASIC = "cyan_skillfish.gfx1013"

# Registers outside the HQD window that the bring-up also touches, grouped by
# block so a missing group is obvious in the snapshot.
EXTRA = [
    # CP: enable/halt, context, and the wake path for a MEC queue
    "CP_STAT", "CP_ME_CNTL", "CP_MEC_CNTL", "CP_MAX_CONTEXT", "CP_DEVICE_ID",
    "CP_PQ_WPTR_POLL_CNTL", "CP_PQ_WPTR_POLL_CNTL1", "CP_PQ_STATUS",
    "CP_MEC_DOORBELL_RANGE_LOWER", "CP_MEC_DOORBELL_RANGE_UPPER",
    # GPUVM
    "GCVM_CONTEXT0_CNTL", "GCVM_CONTEXT0_PAGE_TABLE_BASE_ADDR_LO32",
    "GCVM_CONTEXT0_PAGE_TABLE_BASE_ADDR_HI32",
    "GCVM_CONTEXT0_PAGE_TABLE_START_ADDR_LO32",
    "GCVM_CONTEXT0_PAGE_TABLE_END_ADDR_LO32",
    "GCVM_INVALIDATE_ENG0_SEM", "GCVM_INVALIDATE_ENG0_REQ",
    "GCVM_INVALIDATE_ENG0_ACK",
    "GCVM_L2_PROTECTION_FAULT_CNTL", "GCVM_L2_PROTECTION_FAULT_STATUS",
    # RLC
    "RLC_CNTL", "RLC_GPM_STAT", "RLC_PG_CNTL", "RLC_CGCG_CGLS_CTRL",
    "RLC_SPM_MC_CNTL", "RLC_RLCS_BOOTLOAD_STATUS",
    "RLC_CSIB_ADDR_LO", "RLC_CSIB_ADDR_HI", "RLC_CSIB_LENGTH",
    "RLC_GPM_UCODE_ADDR", "RLC_GPM_UCODE_DATA",
    # GRBM + shader memory model
    "GRBM_CNTL", "GRBM_STATUS", "GRBM_STATUS2", "GRBM_GFX_INDEX",
    "SH_MEM_CONFIG", "SH_MEM_BASES",
    # CU/WGP masks
    "CC_GC_SHADER_ARRAY_CONFIG", "CC_GC_SHADER_ARRAY_CONFIG_GEN0",
    "GC_USER_SHADER_ARRAY_CONFIG", "SPI_PG_ENABLE_STATIC_WGP_MASK",
    "RLC_PG_ALWAYS_ON_WGP_MASK", "GB_ADDR_CONFIG",
    # THM
    "THM_TCON_CUR_TMP",
]

# PSP (MP0) mailbox. Read last, and never written: on this board the ring
# registers hold whatever the last PSP transaction left, and a stray write here
# would confuse the sOS.
PSP = [
    "MP0_SMN_C2PMSG_35", "MP0_SMN_C2PMSG_36", "MP0_SMN_C2PMSG_64",
    "MP0_SMN_C2PMSG_67", "MP0_SMN_C2PMSG_69", "MP0_SMN_C2PMSG_70",
    "MP0_SMN_C2PMSG_71", "MP0_SMN_C2PMSG_81",
]

# The shader-memory registers are per-VMID, so the ones above are vmid 0 and these
# repeat them at vmid 1 (amdgpu programs vmid 0 and every KFD vmid differently).
SHADER_VMID1 = ["SH_MEM_CONFIG", "SH_MEM_BASES"]

# The 56-dword HQD window, CP_MQD_BASE_ADDR .. CP_HQD_PQ_WPTR_HI.
# 0x1fb9 is reserved and has no register name.
HQD = [
    "CP_MQD_BASE_ADDR", "CP_MQD_BASE_ADDR_HI", "CP_HQD_ACTIVE", "CP_HQD_VMID",
    "CP_HQD_PERSISTENT_STATE", "CP_HQD_PIPE_PRIORITY", "CP_HQD_QUEUE_PRIORITY",
    "CP_HQD_QUANTUM", "CP_HQD_PQ_BASE", "CP_HQD_PQ_BASE_HI", "CP_HQD_PQ_RPTR",
    "CP_HQD_PQ_RPTR_REPORT_ADDR", "CP_HQD_PQ_RPTR_REPORT_ADDR_HI",
    "CP_HQD_PQ_WPTR_POLL_ADDR", "CP_HQD_PQ_WPTR_POLL_ADDR_HI",
    "CP_HQD_PQ_DOORBELL_CONTROL", "CP_HQD_PQ_CONTROL",
    "CP_HQD_IB_BASE_ADDR", "CP_HQD_IB_BASE_ADDR_HI", "CP_HQD_IB_RPTR",
    "CP_HQD_IB_CONTROL", "CP_HQD_IQ_TIMER", "CP_HQD_IQ_RPTR",
    "CP_HQD_DEQUEUE_REQUEST", "CP_HQD_DMA_OFFLOAD", "CP_HQD_SEMA_CMD",
    "CP_HQD_MSG_TYPE", "CP_HQD_ATOMIC0_PREOP_LO", "CP_HQD_ATOMIC0_PREOP_HI",
    "CP_HQD_ATOMIC1_PREOP_LO", "CP_HQD_ATOMIC1_PREOP_HI",
    "CP_HQD_HQ_SCHEDULER0", "CP_HQD_HQ_CONTROL0", "CP_MQD_CONTROL",
    "CP_HQD_HQ_STATUS1", "CP_HQD_HQ_CONTROL1", "CP_HQD_EOP_BASE_ADDR",
    "CP_HQD_EOP_BASE_ADDR_HI", "CP_HQD_EOP_CONTROL", "CP_HQD_EOP_RPTR",
    "CP_HQD_EOP_WPTR", "CP_HQD_EOP_EVENTS", "CP_HQD_CTX_SAVE_BASE_ADDR_LO",
    "CP_HQD_CTX_SAVE_BASE_ADDR_HI", "CP_HQD_CTX_SAVE_CONTROL",
    "CP_HQD_CNTL_STACK_OFFSET", "CP_HQD_CNTL_STACK_SIZE",
    "CP_HQD_WG_STATE_OFFSET", "CP_HQD_CTX_SAVE_SIZE",
    "CP_HQD_GDS_RESOURCE_STATE", "CP_HQD_ERROR", "CP_HQD_EOP_WPTR_MEM",
    "CP_HQD_AQL_CONTROL", "CP_HQD_PQ_WPTR_LO", "CP_HQD_PQ_WPTR_HI",
]

VAL_RE = re.compile(r"0x([0-9a-fA-F]+)")


def umr_read(name, select=None):
    cmd = ["umr"]
    if select:
        cmd += ["-sb"] + [str(x) for x in select]
    cmd += ["-r", f"{ASIC}.{name}"]
    try:
        out = subprocess.run(cmd, capture_output=True, text=True, timeout=60)
    except subprocess.TimeoutExpired:
        return None
    # A register that does not answer must not hang the capture; report it.
    if out.returncode != 0:
        return None
    m = VAL_RE.findall(out.stdout)
    if not m:
        return None
    return int(m[-1], 16)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--me", type=int, default=1, help="ME id (1 = first MEC pipe)")
    ap.add_argument("--pipe", type=int, default=0)
    ap.add_argument("--queue", type=int, default=0)
    ap.add_argument("--vmid", type=int, default=0)
    a = ap.parse_args()
    sel = (a.me, a.pipe, a.queue, a.vmid)

    print("# me=%d pipe=%d queue=%d vmid=%d asic=%s" % (*sel, ASIC))
    print("# register\tvalue")
    for name in HQD:
        v = umr_read(name, sel)
        print("%s\t%s" % (name, "NA" if v is None else "%#010x" % v))
    for name in EXTRA:
        v = umr_read(name)
        print("%s\t%s" % (name, "NA" if v is None else "%#010x" % v))
    for name in SHADER_VMID1:
        # GRBM_GFX_CNTL selects the VMID; -sb <me> <pipe> <queue> <vmid> does that
        # selection through the same register, so reuse it with vmid 1.
        v = umr_read(name, (sel[0], sel[1], sel[2], 1))
        print("%s[vmid1]\t%s" % (name, "NA" if v is None else "%#010x" % v))
    for name in PSP:
        v = umr_read(name)
        print("%s\t%s" % (name, "NA" if v is None else "%#010x" % v))
    return 0


if __name__ == "__main__":
    sys.exit(main())
