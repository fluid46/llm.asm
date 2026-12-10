# GRBM and the shader memory model

Two independent things that share the GC segment-0/base space:

- `GRBM_*` — the graphics register bus manager: global status, read timeouts, and
  the **instance select** used to reach per-SE/per-pipe register files.
- `SH_MEM_*` — the shader's view of LDS / scratch / GPUVM, **per VMID**.

| register | local | **abs** | live (V) | we write | meaning |
|---|---|---|---|---|---|
| `GRBM_STATUS` | `0x0da4` | `0x02004` | `0x00003028` | read-only | `CP_BUSY[29]`, `GUI_ACTIVE[31]`; identical cold and live |
| `GRBM_STATUS2` | `0x0da2` | `0x02002` | `0x00000008` | read-only | |
| `GRBM_CNTL` | `0x0da0` | `0x02000` | `0x000000ff` | `READ_TIMEOUT=0xff` | how long a CP read may stall before it reports |
| `GRBM_GFX_INDEX` | `0x2200` **seg1** | `0x0c200` | `0x00000000` | broadcast writes | SE/instance/SA **index** for per-block register files |
| `GRBM_GFX_CNTL` | `0x0dc2` **seg0** | `0x02022` | – | ME/pipe/queue/vmid select | `PIPEID[1:0]`, `MEID[3:2]`, `VMID[7:4]`, `QUEUEID[15:8]` |
| `SH_MEM_CONFIG` | `0x10ad` | `0x0230d` | `0x0000c00c` (vmid 0 and 1) | `0xc00c` | `ADDRESS_MODE_64`, `ALIGNMENT_MODE_UNALIGNED`, `RETRY_MODE_ALL`, `INITIAL_INST_PREFETCH=3` |
| `SH_MEM_BASES` | `0x10aa` | `0x0230a` | `0x00000000` at vmid 0, `0x20001000` at vmid 1 | per VMID | PRIVATE_BASE[15:0] / SHARED_BASE[31:16], in 64 KiB units of the 48-bit aperture |

## `GRBM_CNTL.READ_TIMEOUT` must be programmed before the CP is enabled (S)

`gfx_v10_0_constants_init()`:

```c
if (!amdgpu_sriov_vf(adev))
        WREG32_FIELD15(GC, 0, GRBM_CNTL, READ_TIMEOUT, 0xff);
```

The reset value is 0, which means "no timeout". Then a CP read that never
completes stalls the **bus** instead of returning an error — and on this board a
wedged MMIO read cannot be recovered by the platform watchdog (it is a no-op), so
it costs a power cycle. That is why this is a bring-up step and not a tuning knob.

## `GRBM_GFX_CNTL` is the per-queue select; `GRBM_GFX_INDEX` is not

Easy to conflate, and getting it wrong makes the whole 56-dword HQD window read
back as zeros:

- `GRBM_GFX_CNTL` (`soc15.c:364`, `soc15_grbm_select()`): **one** register holding
  `PIPEID`, `MEID`, `VMID`, `QUEUEID`. This is what selects a CP HQD register
  file, and what `umr --sbank` performs. Writing 0 selects ME0/pipe0/queue0/vmid0.
- `GRBM_GFX_INDEX`: selects SE / shader array / instance for the *graphics* blocks
  (SPI, RLC masks, GRBM_STATUS_SE*). Has three broadcast strobes, bits 29/30/31;
  writing `0xe0000000` in the low bits plus an index reaches every instance.

Both are in the driver and both are validated by `tests/reg_offsets.py`.

## `SH_MEM_CONFIG` — the value and why (V + S)

`DEFAULT_SH_MEM_CONFIG` (`gfx_v10_0.c:3639`):

```c
(SH_MEM_ADDRESS_MODE_64 << ADDRESS_MODE)            /* 0 */
| (SH_MEM_ALIGNMENT_MODE_UNALIGNED << ALIGNMENT_MODE) /* 3 << 2  */
| (SH_MEM_RETRY_MODE_ALL << RETRY_MODE)               /* 0 << 12 */
| (3 << INITIAL_INST_PREFETCH)                        /* 3 << 14 */
= 0x0000C00C
```

`INITIAL_INST_PREFETCH=0` (the reset value) is not a supported mode and can hang
certain instruction patterns (amd-gfx patch, 2019-07). Live confirms `0xc00c` at
**both** vmid 0 and vmid 1.

## `SH_MEM_BASES` — the deviation we got wrong first, and the exact rule (V + S)

`gfx_v10_0_constants_init()`, same loop that sets `SH_MEM_CONFIG` for every vmid:

```c
nv_grbm_select(adev, 0, 0, 0, i);
WREG32_SOC15(GC, 0, mmSH_MEM_CONFIG, DEFAULT_SH_MEM_CONFIG);
if (i != 0) {                       /* <-- vmid 0 is deliberately left alone */
        tmp = REG_SET_FIELD(0, SH_MEM_BASES, PRIVATE_BASE,
                            adev->gmc.private_aperture_start >> 48);
        tmp = REG_SET_FIELD(tmp, SH_MEM_BASES, SHARED_BASE,
                            adev->gmc.shared_aperture_start >> 48);
        WREG32_SOC15(GC, 0, mmSH_MEM_BASES, tmp);
}
```

so on the working GPU `SH_MEM_BASES[vmid 0] = 0x00000000` and
`SH_MEM_BASES[vmid 1] = 0x20001000` — *not* the `0x60006000` of
`DEFAULT_SH_MEM_BASES`, which is only used by
`gfx_v10_0_init_compute_vmid()` for the KFD VMIDs
(`first_kfd_vmid .. 15`).

Two consequences for the driver:

1. Writing a fixed `0x60006000` for every VMID does not match the reference; the
   driver now writes nothing for vmid 0.
2. If the queue's VMID is a KFD vmid (≥ `first_kfd_vmid`), the kernel *does* write
   `0x60006000` there — so "leave it alone" is only right for vmid 0. Both rules
   are the same rule: the value is per-VMID policy, not a constant.

`PRIVATE_BASE`/`SHARED_BASE` are the top bits of the 48-bit flat address space
that LDS (`private`) and scratch/group memory (`shared`) live above; 0 means "no
aperture", which is what vmid 0 (the KMD/KIQ vmid) has.

Selecting the VMID for these writes is `GRBM_GFX_CNTL` with only `VMID[7:4]` set —
i.e. the register value is `vmid << 4`.
