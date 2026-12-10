# Linux ground truth for gfx1013 — register bible

One file per hardware block. For every register the bare-metal driver touches:

| column | meaning |
|---|---|
| **abs** | absolute BAR5 dword offset = `base_address[segment] + mmOFFSET` (`ami_dword * 4` = byte offset) |
| **live** | value read from the **working** Linux GPU on this board (amdgpu up, `renderD128`) |
| **cold** | value read by our own UEFI image before it wrote anything (`reference/run2-tag1-…dat`) |
| **we write** | what `00-engine/baremetal/drivers/amd_gfx1013` programs |
| **source** | the kernel statement that programs or defines it |

## Evidence classes (same discipline as `RESEARCH.md`)

- **(V)** verified on this silicon — a read from the board, by `umr`, by our image,
  or a value decoded from the raw dump.
- **(S)** verified against kernel *source* only. The statement is quoted, the
  hardware consequence is not measured.
- **(R)** community-reported, not independently reproduced.

Anything in this directory is one of those three; nothing is inferred.

## Where the "live" numbers come from

Two captures, both read-only, both committed:

| capture | file | what it is | when |
|---|---|---|---|
| working GPU, whole blocks | `reference/amdgpu-postinit.json` | ``pci_regdump.py`` while amdgpu held the GPU with `fw_load_type=3`; 30 registers **+ the PSP mailbox in `rlc-up-LLMR{1,3,5}.DAT`** | 2026-12-08 |
| working GPU, per-queue | `emulation/live-2026-12-10.tsv` | `umr --sbank 1 0 0 0` HQD window + the block registers, 76 registers | 2026-12-10 |
| our own cold image | `reference/run2-tag1-cold-with-psp-mailbox.dat` | 35 registers, nothing written yet | 2026-12-08 |

The umr capture is the only way to read **per-queue** registers: `/dev/mem` is
denied (`IO_STRICT_DEVMEM`) and the sysfs BAR reads fail on this board, so the
kernel-mediated path is both the only one and the safe one.

## Reproducing a capture (commands that were actually used)

```
# IP block bases (no asic file needed: the table comes from the GPU)
sudo umr -ddt

# one register, block-addressed
sudo umr -r cyan_skillfish.gfx1013.RLC_GPM_STAT

# the whole set, offline-decodable
sudo python3 bc250/emulation/read_live.py > snapshot.tsv

# per-queue HQD window: ME 1 = first MEC pipe (kgd_hqd_load's acquire_queue)
sudo umr -sb 1 0 0 0 -r cyan_skillfish.gfx1013.CP_HQD_PQ_CONTROL

# a KFD AQL user queue, if one ever exists on this board (it does not by default)
sudo umr -uq kfd
```

`-sb <me> <pipe> <queue> <vmid>` performs the `GRBM_GFX_CNTL` write that
`nv_grbm_select()` does (`kernel_refs/soc15.c:364`), i.e. it selects the same
queue register file our `amd_hqd_select` writes. Without it the whole HQD block
reads back zero — that mistake cost a hardware cycle.

## Files

| file | block | registers |
|---|---|---|
| [`psp.md`](psp.md) | MP0 (PSP mailbox) | `C2PMSG_35/36/64/67/69/70/71/81` |
| [`rlc.md`](rlc.md) | RLC | `RLC_CNTL`, `RLC_GPM_STAT`, `RLC_PG_CNTL`, `RLC_CGCG_CGLS_CTRL`, `RLC_SPM_MC_CNTL`, `RLC_RLCS_BOOTLOAD_STATUS`, `RLC_CSIB_*`, `RLC_GPM_UCODE_*` |
| [`cp.md`](cp.md) | CP (uCode load, enable, context) | `CP_STAT`, `CP_ME_CNTL`, `CP_MEC_CNTL`, `CP_MAX_CONTEXT`, `CP_DEVICE_ID`, `CP_PFP/CE/ME/MEC_*` ucode ports |
| [`hqd-aql.md`](hqd-aql.md) | CP HQD / AQL queue | the 56-dword window `CP_MQD_BASE_ADDR`…`CP_HQD_PQ_WPTR_HI`, `CP_PQ_WPTR_POLL_CNTL{,1}` |
| [`gpuvm.md`](gpuvm.md) | GMC/GCVM | `GCVM_CONTEXT0_*`, `GCVM_INVALIDATE_ENG0_*`, PTE flags |
| [`shader-memory.md`](shader-memory.md) | GRBM / shader memory model | `GRBM_CNTL`, `GRBM_GFX_CNTL`, `GRBM_GFX_INDEX`, `SH_MEM_CONFIG`, `SH_MEM_BASES` |
| [`cu-masks.md`](cu-masks.md) | CU/WGP enumeration + power gating | `CC_GC_SHADER_ARRAY_CONFIG`, `GC_USER_SHADER_ARRAY_CONFIG`, `SPI_PG_ENABLE_STATIC_WGP_MASK`, `RLC_PG_ALWAYS_ON_WGP_MASK`, `GB_ADDR_CONFIG` |

Sequence and value expectations: [`../bringup-sequence.md`](../bringup-sequence.md).
The machine-checked version of the offsets: `00-engine/baremetal/tests/reg_offsets.py`
(142 register facts — 70 absolute offsets, 39 local offsets, 23 bitfields,
10 IP block bases — 0 mismatches).

## Source files this bible cites

In `/home/dan/dev/bc250-community/kernel_refs/` (taken from the board's own
kernel tree):

| file | used for |
|---|---|
| `gc_10_1_0_offset.h` | every register offset + `_BASE_IDX` |
| `gc_10_1_0_sh_mask.h` | every field shift/mask |
| `gfx_v10_0.c` | RLC start/stop, CP enable, CP ucode load, `constants_init`, `kiq_init_queue` |
| `kfd_gfx_v10.c` | `acquire_queue`, `kgd_hqd_load` |
| `kfd_mqd_v10.c` | KFD `update_mqd` (AQL user queue values) |
| `v10_structs.h` | `struct v10_compute_mqd` |
| `soc15.c` | `soc15_grbm_select` |
| `mp_11_0_8_offset.h`, `thm_10_0_offset.h` | PSP + thermal offsets (added to that checkout for this work, from `torvalds/linux` v6.12) |

Cited by function name rather than line number where the statement is in a file
this repo does not carry (`psp_v11_0.c`, `psp_v11_0_8.c`, `gfxhub_v2_1.c`,
`gmc_v10_0.c`, `amdgpu_gmc.c`, `amdgpu_psp.h`): those were read from
`torvalds/linux` **v6.12** and the quoted statements have not changed since 5.15.

## Gap: what is still missing from the reference

The board was **down** (`No route to host`) for this work, so the capture could
not be extended. Specifically still uncaptured from the working GPU:

| register(s) | why it matters | command |
|---|---|---|
| `MP0_SMN_C2PMSG_81`, `_67`, `_35`, `_36` | sOS liveness signature, ring wptr, bootloader handshake — cold values exist, **working-GPU values do not** | `umr -r cyan_skillfish.gfx1013.MP0_SMN_C2PMSG_81` |
| `CP_PQ_WPTR_POLL_CNTL{,1}` | whether the working KIQ arms the **wptr poller**, which is the doorbell-free submit path the M2 gate needs | `umr -r cyan_skillfish.gfx1013.CP_PQ_WPTR_POLL_CNTL` |
| `RLC_CSIB_*` on the bare-metal image | `amdgpu-postinit.json` has them live (`0x1ffeb000/0xf4/0x3b5`) but we never program CSB | already captured live |
| `GCVM_INVALIDATE_ENG0_SEM` | amdgpu only uses the semaphore for the MMHUB; confirms we can ignore it | `umr -r …GCVM_INVALIDATE_ENG0_SEM` |
| a real **AQL** queue | every AQL-specific `CP_HQD_PQ_CONTROL` field is (S) only: the only live queue on this board is the PM4 KIQ ring | `umr -uq kfd` after a RADV compute dispatch |

`emulation/PENDING-CAPTURE.txt` lists the same set in the form the harness reads.
