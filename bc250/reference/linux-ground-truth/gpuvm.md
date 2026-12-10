# GPUVM — GCVM context registers, TLB invalidation, PTE flags

The GPU's MMU. Its registers are in GC **segment 0** (`base_address[0] = 0x1260`);
missing that base was a bug in our own driver (see `../RESEARCH.md`
"Base-offset audit").

| register | local | **abs** | cold (V) | live (V) | we write | meaning |
|---|---|---|---|---|---|---|
| `GCVM_CONTEXT0_CNTL` | `0x1620` | `0x02880` | `0x007ffe80` | `0x007ffe01` | `0x007ffe01` | per-context (VMID) enable + fault reporting |
| `GCVM_CONTEXT0_PAGE_TABLE_BASE_ADDR_LO32` | `0x168b` | `0x028eb` | `0` | `0x6fe00001` | `PDB` | **bit 0 = PTE `VALID`** |
| `GCVM_CONTEXT0_PAGE_TABLE_BASE_ADDR_HI32` | `0x168c` | `0x028ec` | – | `0x00000004` | upper 32 | |
| `GCVM_CONTEXT0_PAGE_TABLE_START_ADDR_LO32` | `0x16ab` | `0x0290b` | – | – | GART start | range of the identity aperture |
| `GCVM_CONTEXT0_PAGE_TABLE_END_ADDR_LO32` | `0x16cb` | `0x0292b` | – | – | GART end | |
| `GCVM_INVALIDATE_ENG0_REQ` | `0x1643` | `0x028a3` | `0x02f80000` | `0x00f80040` | `0x0008…` per vmid | issue a TLB invalidate |
| `GCVM_INVALIDATE_ENG0_ACK` | `0x1655` | `0x028b5` | `0` | `0x00000020` | read-only | **per-VMID** acknowledgement bits |
| `GCVM_INVALIDATE_ENG0_SEM` | `0x1631` | `0x02891` | – | – | not used | semaphore; amdgpu uses it only for the MMHUB |

## `GCVM_CONTEXT0_CNTL` (V, decoded from the live value)

`0x007ffe01` = `ENABLE_CONTEXT=1`, `PAGE_TABLE_DEPTH=0` (4 levels),
`PAGE_TABLE_BLOCK_SIZE=0`, and **all** protection-fault reporting set:
`RANGE_*`, `DUMMY_PAGE_*`, `PDE0_*`, `VALID_*`, `READ_*`, `WRITE_*`, `EXECUTE_*`
(each `_ENABLE_INTERRUPT` and `_ENABLE_DEFAULT`).

Cold reads `0x007ffe80`: same register with `ENABLE_CONTEXT=0`. So the only
difference on a working GPU is the enable bit — an earlier version of our driver
invented `ENABLE | (3<<1)` (depth 1) for it, which is a different page-table
depth and would have walked garbage.

Source: `gfxhub_v2_1_enable_system_domain()` sets `ENABLE_CONTEXT=1`,
`PAGE_TABLE_DEPTH=0`, `RETRY_PERMISSION_OR_INVALID_PAGE_FAULT=0`; the fault bits
are the register's reset defaults left alone.

## The PT base carries the `VALID` bit (V + S) — and that is not a mistake

`gfxhub_v2_1_setup_vm_pt_regs()` writes `lower_32_bits(page_table_base)` verbatim,
with no OR. The bit comes from the caller — `amdgpu_gmc_pd_addr()`
(`amdgpu_gmc.c:127`):

```c
if (adev->asic_type >= CHIP_VEGA10) {
        uint64_t flags = AMDGPU_PTE_VALID;
        amdgpu_gmc_get_pde_for_bo(bo, -1, &pd_addr, &flags);
        pd_addr |= flags;
}
```

So the root page-directory address must carry `AMDGPU_PTE_VALID` (bit 0), which is
exactly why the live value is `0x6fe00001` and not `0x6fe00000`. We wrote the bare
aligned address; fixed.

Bit 0 of the *PDE* means "valid" and the rest of the PDE in the register is
already byte-aligned, so `PTB | 1` is the whole fix.

## TLB invalidation: the ACK is per-VMID and sticky (V + S)

`gmc_v10_0_flush_gpu_tlb()` (`gmc_v10_0.c:250`):

```c
WREG32_RLC_NO_KIQ(req, inv_req, hub_ip);
/* Issue a dummy read to wait for the ACK register to be cleared ... */
if ((vmhub == AMDGPU_GFXHUB(0)) && (ip_version < IP_VERSION(10, 3, 0)))
        RREG32_RLC_NO_KIQ(req, hub_ip);
for (...) { tmp = RREG32_RLC_NO_KIQ(ack, hub_ip); tmp &= 1 << vmid; if (tmp) break; }
```

Three things this pins down:

1. **The wait is `ack & (1 << vmid)`, not `ack == inv_req`.** The ACK register
   holds one bit per VMID and bits stay set from earlier flushes — the live value
   `0x20` is *bit 5*, left over from an amdgpu flush of vmid 5, not ours. REQ and
   ACK do not even agree with each other (`0x40` vs `0x20`), which is the whole
   point: they are history, not a handshake for the command you just wrote.
   Comparing the whole register (or waiting for it to be 0) is wrong and was a bug
   in our second invalidate inside one bring-up.
2. **`0x00000020` in the live dump therefore proves nothing about vmid 0** — the
   `PER_VMID_INVALIDATE_ACK` field is not a "flush done" flag for the current
   command.
3. Before 10.3 the kernel does a dummy **read of `REQ`** to let the ACK clear,
   because the fast GRBM interface could otherwise return a stale ACK
   immediately. Our part is 10.1.3, so it applies.

`inv_req` is built by `gfxhub_v2_1_get_invalidate_req()`:
`PER_VMID_INVALIDATE_REQ = 1 << vmid`, `FLUSH_TYPE`, `INVALIDATE_L2_PTES`,
`INVALIDATE_L2_PDE0/1/2`, `INVALIDATE_L1_PTES`. Live `0x00f80040` decodes as
`PER_VMID_INVALIDATE_REQ=0x40` (bit 6 = vmid **6**, yet another leftover),
`FLUSH_TYPE=0`, and all five invalidate bits set — so the field pattern to copy is
`0x00f80000 | (1 << vmid)`.

**Which engine?** `gmc_v10_0_flush_gpu_tlb()` uses `eng = 17` for GART flushes
(`hub->vm_inv_eng0_req + hub->eng_distance * 17`), not engine 0. Engine 0 is the
one the KIQ/MEC path uses. For a bare-metal bring-up both work — they are 17
independent invalidate queues — but a *stale* ACK on engine 0 from a previous
flush is a good reason to use engine 17 exactly as the kernel does.

## PTE flags for gfx10 (S, and one bug found by the simulator)

`AMDGPU_PTE_*` for GC 10.1 (`amdgpu_vm.h` / `gmc_v10_0.c` `get_vm_pte`):

| bit | name | note |
|---|---|---|
| 0 | `VALID` | required |
| 1 | `SYSTEM` | **system memory (GTT/system RAM) pages must set this.** `gmc_v10_0_get_vm_pde()` only maps through `vram_mc2pa()` for non-SYSTEM pages |
| 2 | `SNOOPED` | coherent |
| 4 | `EXECUTABLE` | kernel code fetch |
| 5 | `READABLE` | |
| 6 | `WRITEABLE` | |
| 48..50 | `MTYPE` | gfx10 puts MTYPE at **bit 48**, not bit 57 (that is gfx9 VG10); `MTYPE_CC = 2` |

The `SYSTEM` bit was missing from every system-RAM mapping in the bring-up, and
the MTYPE was at the gfx9 position, which also set bit 58 (`NOALLOC`). Both fixed.

## Apertures: what the *firmware's* GART bounds, and what ours does

- The PSP and the CP's instruction-cache fetches before our page tables exist go
  through the firmware GART, ~512 MiB (why `amd_lowmem.asm` exists).
- Our own GPUVM page tables are not bounded by that: we can identity-map whatever
  the loader's memory map gives us (`../plans/2026-12-09-board-cycle-plan.md` §4b/4c).
- `SH_MEM_*` decides the *shader's* view of LDS/scratch/GPUVM, not the page
  tables — see `shader-memory.md`.
