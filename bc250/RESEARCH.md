# RESEARCH — AMD BC-250 (gfx1013) community knowledge

Everything here is either **(V) verified by us** on the live test board / upstream
source, or **(R)** reported by the community and **not** independently verified by
this project. Do not treat (R) facts as ground truth without re-checking.

## 0. Test board facts (V — read-only, `ssh bc250@192.168.50.222`)

| item | value |
|---|---|
| OS / kernel | CachyOS, `7.3.6-3.453-cachyos-bc250` (custom, has `bc250_*` module params) |
| CPU | 8 cores / 16 threads visible (Zen2), governor `schedutil`, 800–3200 MHz |
| GPU | `1002:13fe` Cyan Skillfish, driver `amdgpu`, **GC 10.1.3**, register window **BAR5** 512 KiB @ `0xFE800000` (BAR0 is the 256 MiB framebuffer aperture @ `0xc0000000`, BAR2 2 MiB doorbells @ `0xd0000000`) |
| Memory | 15 566 640 kB total; **VRAM 512 MiB**, **GTT ~7600 MiB**; zram/zswap on |
| Discovery | `umr -ddt`: GC base `0x1260`, THM `0x16600`, HDP `0xf20`, MMHUB `0x1a000`, SMUIO `0x16800`, SDMA0/1 `0x1260` |
| CU registers | `CC_GC_SHADER_ARRAY_CONFIG = 0xffe00000`, `SPI_PG_ENABLE_STATIC_WGP_MASK = 0x1f`, `RLC_PG_ALWAYS_ON_WGP_MASK = 0x1f` |
| KFD | node 1: `simd_count 48`, `cu_per_simd_array 10`, `simd_per_cu 2`, `device_id 5118` |
| Patched module params | `bc250_cc_write_mode=0`, `bc250_flush_by_runlist=0`, `bc250_gfx_queues=1`, … |
| Telemetry | Tctl 45.6 °C, edge 39 °C, `pp_dpm_sclk` = 1500 MHz (states 350/1500/2230) |
| Firmware | `cyan_skillfish2_{ce,me,mec,mec2→mec,pfp,rlc,sdma,sdma1}.bin(.zst)`; PSP TMR 4 MiB @ `0xf41f800000` |
| ROCm | **not installed** (`rocminfo`/`hipcc`/`rocm-smi` absent); `opencl-mesa` present |
| Vulkan | RADV `AMD BC-250 (RADV GFX1013)`, Mesa 26.3.1, subgroupSize 64, 64 KiB LDS |

**(V) CU-unlock ambiguity (mechanism found, one anomaly open).** Register state is
fully unlocked (`SPI=0x1f`, `RLC=0x1f`, `CC=0xffe00000`), and `0x226f` matches the
community's CC offset. Yet KFD reports `simd_count 48` → 24 CU. The mechanism is
now pinned from source: `gfx_v10_0_get_wgp_active_bitmap_per_sh()` computes
`~(~bitmask(max_cu_per_sh>>1) | CC | USER)`, so the fuse can only *reduce* the
count below `max_cu_per_sh`, which comes from the GPU_INFO blob's
`gc_num_cu_per_sh` (`amdgpu_device.c:2417`). With `max_cu_per_sh = 10` the fuse
alone gives 24 and clearing it gives 40 — which is exactly what the community
patch does (it writes **0** to `CC_GC_SHADER_ARRAY_CONFIG`, not a mask). The
running module has `bc250_cc_write_mode=0`, so it never clears the fuse and the
count stays at the harvested 24. See
[`reference/linux-ground-truth/cu-masks.md`](reference/linux-ground-truth/cu-masks.md)
for the formula, the patch, and the one thing still unexplained: our image reads
`CC=0xfff80000` cold on every boot while a Linux boot reads `0xffe00000`, and
stock amdgpu only ever *reads* that register. **Do not use the live CC value as a
reference until the writer is identified.** Dispatch at 40 CU is still unmeasured.

## 0b. Memory model: the four numbers (verified 2026-12-09, from amdgpu source)

"16 GB shared GDDR6, and the OS sees 512 MiB VRAM + ~7.4 GiB GTT" is a misleading
summary: it makes the driver's defaults look like hardware limits. There are four
distinct numbers on this board, and only the first is hardware.

| # | number | on this board | source | changeable |
|---|---|---|---|---|
| 1 | physical memory | 16 GB GDDR6, one shared pool (UMA APU - "VRAM" and "system RAM" are the same chips) | hardware | no |
| 2 | RAM the OS sees | `MemTotal 15 566 640 kB` (~14.85 GiB) | firmware/PSP reservations plus the UMA carve-out, subtracted from the same DRAM | BIOS |
| 3 | "VRAM" | 512 MiB | **the UMA split in BIOS** - set to 512M on this board | BIOS setting |
| 4a | GTT *pool* | 7600 MiB (`N of GTT memory ready`) | `amdgpu.gttsize = -1` -> `ttm_tt_pages_limit()` = **half of total RAM** (amdgpu_ttm.c) | `amdgpu.gttsize=<MB>` |
| 4b | GART *aperture* | 512 MiB (`GART: 512M 0x0 - 0x1FFFFFFF`) | `amdgpu.gart_size = -1` -> gfx10 default `512ULL << 20` (gmc_v10_0_sw_init, `default:` case for GC 10.1.x) | `amdgpu.gart_size=<MB>` |

**The number that matters is 4b, not 4a.** `amdgpu_gtt_mgr_init()` sizes its DRM
allocator as `(gart_size >> PAGE_SHIFT) - 2*AMDGPU_GTT_MAX_TRANSFER_SIZE`, i.e.
**~511.5 MiB**, while the resource manager is merely *accounted* for 7600 MiB. So
with stock defaults the GPU can address about half a gigabyte of system memory,
not seven gigabytes. Anything that claims ~13 GiB of GTT on this board is running
with a raised `gart_size` (the community ROCm setups also raise
`ttm.pages_limit`), not on defaults.

**What this means for the bare-metal port.** We build the page tables
(`amd_gpuvm.asm`), so the GPU-visible window is whatever we map, sized from the
loader's memory map - the 512 MiB figure does not bind us. The ~512 MiB ceiling
that bit us with the PSP is the *firmware's* GART aperture (hence
`amd_lowmem.asm` placing PSP-visible buffers below 512 MiB); our own GPUVM
mappings are limited only by the page tables we build and the RAM we have.
Bandwidth (~350 GB/s) is **(R)** community-reported; we have not measured it.

## 0c. Live-reference emulation: the working GPU is the oracle (2026-12-10)

The board boots Linux with a fully initialised gfx1013 and a live, correctly
programmed hardware queue. `bc250/emulation/read_live.py` captures that state with
`umr` (read-only), `report.py` decodes it using shifts/masks parsed out of
`gc_10_1_0_sh_mask.h` and diffs it field by field against what our driver
programs. The snapshot is committed (`live-2026-12-10.tsv`) so the comparison runs
offline.

**Why umr and not /dev/mem:** `/dev/mem` is denied on this board
(`IO_STRICT_DEVMEM`) and the sysfs BAR resources fail, so umr's kernel-mediated
access is the only path to real registers. It also cannot wedge anything.

**Key trick:** `umr --sbank <me> <pipe> <queue> <vmid>` performs the same
`GRBM_GFX_CNTL` selection our `amd_hqd_select` does, so the capture reads the
*same* queue file the driver writes (ME 1 / pipe 0 / queue 0). Without the
selection the reference looks empty and the comparison is meaningless - that
mistake cost a debug cycle on hardware.

### What matched (all of it, first try)

| register | live value | note |
|---|---|---|
| `GCVM_CONTEXT0_CNTL` | `0x007ffe01` | ENABLE + every protection fault |
| `GRBM_CNTL` | `0x000000ff` | READ_TIMEOUT=0xff |
| `SH_MEM_CONFIG` | `0x0000c00c` | same at vmid 0 **and** vmid 1 |
| `RLC_CNTL` / `RLC_GPM_STAT` | `1` / `0x00b40016` | RLC running microcode |
| `CP_HQD_ACTIVE` / `CP_HQD_VMID` | `1` / `0` | queue live on vmid 0 |
| `CP_HQD_QUANTUM` | `0x111` | EN\|SCALE\|DURATION |
| `CP_HQD_IB_CONTROL` | `0x00300000` | MIN_IB_AVAIL_SIZE=3 |
| `CP_MQD_CONTROL` | `0x00000100` | PRIV_STATE=1 |
| `CP_HQD_EOP_CONTROL` | `0x8` | EOP_SIZE for a 2048-byte ring |

### Two deviations it found, both fixed

1. **`GCVM_CONTEXT0_PAGE_TABLE_BASE_ADDR_LO32`** - the reference is
   `0x6fe00001`: the base **with bit 0 set** (PTE `VALID`). We wrote the bare
   page-aligned address, i.e. a context without its valid bit.
2. **`SH_MEM_BASES`** - amdgpu only programs it for `vmid != 0`, deriving it from
   the GMC apertures (live: vmid 0 = `0x0`, vmid 1 = `0x20001000`), so a fixed
   `0x60006000` was not the reference. The driver now leaves it alone.

### And one latent bug the simulator caught the same night

Turning on stages 6-8 in PSP mode made the host simulator segfault on the first
run: five sites in the bring-up did `add rdi, [rsp+FW_UCODE_OFFSET]`, a 64-bit
read of the 32-bit `ucode_offset`, pulling `ucode_crc` (at +28) into the pointer's
high half - the identical defect already fixed in `amd_psp_load_cur`. It was
latent only because PSP mode skipped those stages. On hardware it would have
streamed garbage into the CP ucode port, which is the class of write that has
wedged this board before.

### Still open in the reference comparison

`CP_HQD_PQ_DOORBELL_CONTROL` (live `0xe0000018` = DOORBELL_EN + offset 24, ours 0)
and the AQL-specific `CP_HQD_PQ_CONTROL` fields cannot be settled from the KIQ,
which is a PM4 ring. A KFD *compute* queue would settle both; the only way to get
one on this board is a Vulkan compute dispatch through RADV.

### 2026-12-10, second round (offline: the board was down)

The comparison was extended to the whole driver from source, and three things came
out of it that the register diff alone could not show. All of them are written up
with citations in [`reference/linux-ground-truth/`](reference/linux-ground-truth/)
and folded into [`reference/bringup-sequence.md`](reference/bringup-sequence.md).

1. **There is no MMIO submit path for a MEC queue.**
   `gfx_v10_0_ring_set_wptr_compute()` writes a doorbell when
   `ring->use_doorbell` and otherwise prints `"%s requires doorbell!"` and writes
   **nothing**; the `CP_RB0_WPTR` fallback exists only for the GFX ring. Our
   `amd_aql_submit` writes `CP_HQD_PQ_WPTR_LO` and expects the MEC to notice, which
   nothing in amdgpu does. This upgrades "doorbell-less submit is unverified" to
   "the kernel says it cannot work", and the doorbell-free alternative is the CP's
   own wptr poller: `CP_HQD_PQ_WPTR_POLL_ADDR` +
   `CP_PQ_WPTR_POLL_CNTL1 = queue mask` + `CP_PQ_WPTR_POLL_CNTL.EN`, with
   `POLL_ACTIVE[30]` as a direct observation.
2. **`RPTR_BLOCK_SIZE` is 5 in KFD's builder and 9 on the live queue.** Same
   field, two kernel code paths (KFD user queue vs KMD ring). One constant, one
   boot to test if the queue loads but never fetches.
3. **The kernel brings GPUVM up before the CP microcode**, and we do the opposite:
   our stages 6-8 point `CP_*_IC_BASE_LO/HI` at a GPU VA and only *then* (stage
   10b/11) enable GPUVM context 0. amdgpu's IP block order (gmc, then gfx) makes
   that impossible for the kernel. If the MEC misbehaves at stage 8, this is the
   first suspect — and it also means "the MEC has no microcode" was never
   established, only "the MEC register block did not answer".

Also learned, and worth not re-deriving: the HQD window's **address fields do not
read back** (`CP_MQD_BASE_ADDR == _HI == 0xf4`, `CP_HQD_PQ_BASE == 0` on a
provably live queue), so a queue load must be validated from `ACTIVE`,
`PQ_CONTROL`, `WPTR_LO`, `RPTR` and `CP_HQD_ERROR` — never from the base registers.
And the invalidate ACK is **per-VMID and sticky** (`ack & (1 << vmid)`; the live
`0x20` is another VMID's leftover), which is what made a second invalidate inside
one bring-up short-circuit.

The harness grew accordingly: `report.py` now merges both committed snapshots,
checks 19 values (`EXPECT`), validates that `read_live.py`'s 55 HQD names cover the
56-dword window with the one reserved hole (`--check-hqd-map`), and lists the 14
registers that still have no live value with the exact umr command for each
(`emulation/PENDING-CAPTURE.txt`). That list is the first thing to run when the
board returns.

## 1. Evidence table

Re-checked 2026-12-10: the four load-bearing claims (40 CU, BAR5, GC base, firmware
versions) are re-verified by evidence class in
[`reference/community-verification.md`](reference/community-verification.md), which
also records what each remaining (R) would need to become (V).

| # | Discovery | Author / project | Implementation | Requirements | Limitations | Verified | Reusable by LLM.ASM |
|---|---|---|---|---|---|---|---|
| 1 | 40 CU needs **three** registers, and the patch *clears* CC rather than writing a mask | duggasco (`bc250-40cu-unlock`) | `CC_GC_SHADER_ARRAY_CONFIG = 0` (enumeration) **+** `SPI_PG_ENABLE_STATIC_WGP_MASK=0x1f` (dispatch gate) **+** `RLC_PG_ALWAYS_ON_WGP_MASK=0x1f`; kernel patch with `bc250_cc_write_mode`, applied inside `gfx_v10_0_get_cu_info()` | patched `amdgpu`, reboot | 1.61× at 1500 MHz (R); the live `CC` value is not a reliable reference (see §0) | (R) A/B/A by author; patch read line by line (S) 2026-12-10; register offsets + the fuse itself (V) by us | **Yes** — all three registers are in the bare-metal GPU init |
| 2 | CC offset | duggasco | "GC offset 0x0226f" | — | — | (V by us) `0x1260+0x100f=0x226f` | Yes — `amd_regs.inc` |
| 3 | Enumerated-count formula | Linux `gfx_v10_0.c` | `wgp_active = ~( ~bitmask(max_cu_per_sh>>1) \| (CC>>16) \| (USER>>16) )` | — | capped by `max_cu_per_sh`, which comes from the GPU_INFO blob's `gc_num_cu_per_sh` (`amdgpu_device.c:2417`) — that is *why* a stock boot reports 24 | (S) upstream source, two functions read together 2026-12-10 | Yes — implemented in `amd_mmio.asm` with the part topology hardcoded (10 CU/SH, 4 arrays) |
| 4 | 8-core CPU unlock + ACPI fix | GonzaloLombardi (`bc250-hub`), SMN `0x0115A870` via SMU Q3 mailbox | runtime SMN write / kernel patch | root | CPU-only | (V on board) 16 threads active; script on board uses SMN `0x0115A870` | Bare metal: SMN writes are possible from UEFI |
| 5 | ROCm on gfx1013 needs 4 driver changes | akandr (`bc250-rocm`), GabriWar, anrp, VoodooMods | patched `amdgpu`: 40 CU (`bc250_cc_write_mode`), PASID flush via MMIO (`bc250_flush_pasid_kiq=0`), runlist flush on unmap/map (`bc250_flush_by_runlist=3`), 4 KiB SVM fragments (`bc250_sysmem_frag_max=0`, `_scope`) | Fedora 44 / 6.18+; `ttm.pages_limit=4194304`; `amdgpu.gpu_recovery=0` | GPU reset takes the host down; KFD 13.1 GiB limit; rare page fault wedges the queue | (R) extensively logged by author; (V) the board's module already carries these params | **Partly** — informs what hardware state must be programmed, but the driver is Linux-only, so bare metal must reproduce it |
| 6 | SDMA firmware mismatch | GabriWar / akandr | use **navi12** SDMA microcode instead of the board's | — | — | (R) | Bare metal: choose the SDMA blob deliberately |
| 7 | rocBLAS needs native gfx1013 build | akandr | build rocBLAS 7.1.1 for gfx1013 (~50 min on board); comgr 13-byte patch (needed pre-7.2) | ROCm source tree | Linux/HIP only | (R), with full numerical check logs | Not directly; validation tool only |
| 8 | llama.cpp ROCm works but is quantised-slow at depth | akandr | 13 patches, `-DGGML_HIP_NO_VMM=ON`, `-fa on`, `HSA_ENABLE_SDMA=0` | as #5 | ROCm loses to Vulkan at long context (≈2/3 by 16 K on 14B/27B) | (R) | Confirms **Vulkan or native** is competitive; supports a native ISA path |
| 9 | Runtime WGP masking + soak/clock sweeps | GonzaloLombardi (`bc250-hub`) | UMR runtime masking, `sweep-clocks.sh`, `soak-test.sh`, `undervolt-test.sh` | UMR | Linux tooling | (R) scripts, unrun | Methodology reusable for our own stability tests |
| 10 | Governor | filippor `cyan-skillfish-governor` (SMU branch), used by moraine & wdonega | SMU mailbox governor; default single V/F point ⇒ holds 1500 MHz | Linux service | reports clock/power wrong in 8-core mode (moraine) | (R) | Bare metal: SMU mailbox is the long-term path for clocks |
| 11 | Prefill/decode ceilings & op-level tradeoffs | akandr (`bc250-rocm` figures/logs) | measurement harness + figures (roofline, decode-vs-depth, RM- vs Vulkan-per-op) | — | one board | (R) with logs | Method + expectations for our benchmarks |
| 12 | Minimal-OS memory diet | hojnikb (`moraine`) | Alpine+musl+busybox+OpenRC; RADV-only Mesa; kernel reclaims ~137 MiB; GTT sized at boot to "all minus reserve" | Alpine | Linux appliance; still needs a kernel + driver | (R) README, not re-measured | **Yes, the *ideas***: reclaim reserved memory, size GTT early, run zero background services |
| 13 | Vocabulary pruning | moraine | drop non-Latin tokens, no requantisation; ~360–400 MiB + 11–20 K context on a 27B | — | English/Latin only | (R) | Out of scope (LLM.ASM GGUF path is model-agnostic) |
| 14 | BIOS/VRAM/overclocking docs | elektricM (`amd-bc250-docs`) | flashing, VRAM split, recovery, distro + RADV/mesa notes | — | hardware risk | (R) docs | Bare metal: VRAM split is a BIOS choice we must read, not set |
| 15 | `bc250-toolkit.sh` live CU/WGP manager | found on the board (`~/bc250-cu-live-manager.sh`) | UMR register R/W + systemd + SMN CPU unlock, WGP-level masking | UMR, root | Linux | (V) file present; contents read | Register offsets/logic reusable |

## 2. Community repositories (cloned to `/home/dan/dev/bc250-community/`)

- `GonzaloLombardi/bc250-hub` — docs: 8-core unlock, ACPI, governor tuning, mutable-distro kernel patch, UMR runtime WGP masking, soak/clock scripts.
- `duggasco/bc250-40cu-unlock` — the 40 CU register discovery + `amdgpu` patch + whitepaper.
- `akandr/bc250-rocm` — the most complete ROCm-on-gfx1013 work: `INVESTIGATION.md` (3 905 lines), patches, logs, figures, `reproduce.sh`.
- `GabriWar/bc250-rocm-working` — patched `amdgpu.ko`, native gfx1013 rocBLAS artifacts, runlist-flush and navi12-SDMA findings.
- `wdonega/bc250-llm-setup` — appliance setup scripts (preflight, drivers, sensors, RAM/GTT, llama.cpp, governor, 40 CU, head/worker).
- `elektricM/amd-bc250-docs` — BIOS (flash/VRAM/OC/recovery), Linux distros, Mesa/RADV, hardware.
- `akandr/bc250` — measured article: stock 24 CU vs patched 40 CU perf, context quality, KV quant, provenance ledger.
- `hojnikb/moraine` — minimal Alpine LLM appliance (resource-efficiency lessons).

## 3. Register/offset ground truth (V)

From `umr -ddt` (live IP_DISCOVERY) + `include/asic_reg/gc/gc_10_1_0_offset.h`:

```
GC     base 0x1260   CC_GC_SHADER_ARRAY_CONFIG      = 0x226f   (local 0x100f)
                     CC_GC_SHADER_ARRAY_CONFIG_GEN0 = 0x226b
                     GC_USER_SHADER_ARRAY_CONFIG    = 0x2270   (local 0x1010)
                     SPI_PG_ENABLE_STATIC_WGP_MASK  = 0x24d7   (local 0x1277)
                     RLC_PG_ALWAYS_ON_WGP_MASK      = 0x5eb3   (local 0x4c53)
                     GRBM_STATUS                    = 0x2004   (local 0x0da4)
                     GRBM_GFX_INDEX                 = 0x3460   (local 0x2200)
THM    base 0x16600  THM_TCON_CUR_TMP               = 0x16600  (CUR_TEMP = [31:21], 1/8 °C)
```

Bitfields: `GRBM_GFX_INDEX` instance[3:0]/SA[11:8]/SE[19:16] + broadcast strobes
[29..31]; `CC…INACTIVE_WGPS` = [31:16]; `SPI…WGP_MASK` = [4:0].

## 4. Firmware the bare-metal loader must stage

`cyan_skillfish2_me.bin`, `_pfp.bin`, `_ce.bin`, `_mec.bin` (and `_mec2` alias),
`_rlc.bin`, `_sdma.bin`, `_sdma1.bin`. PSP (`psp_v11_0_8`) is already running
(booted by platform firmware; 4 MiB TMR reserved at `0xf41f800000`).

**Corrected (2026-12-10): there is no autoload path on this part.**
`psp_v11_0_8` sets `autoload_supported = false` and its funcs table has no
`init_microcode`, so no SOS is loaded, no TOC exists, and `AUTOLOAD_RLC` is never
sent (`amdgpu_firmware_info`: `SOS feature version 0`, `TOC feature version 0`; a
kprobe of `psp_cmd_submit_buf` shows `SETUP_TMR` + ten `LOAD_IP_FW` frames and
nothing else). The `gfx_v10_0_rlc_backdoor_autoload_*` functions exist but are
unreachable here. The path is the PSP's IP-firmware load — see
[`reference/bringup-sequence.md`](reference/bringup-sequence.md).

## 5. Unresolved questions

1. **Does the unlocked register state actually dispatch 40 CU?** The enumeration
   mechanism is now known (see §0), but no kernel of ours has ever run, so the
   performance/behaviour of WGP 3..5 is unmeasured. One AQL kernel timed at 24 vs
   40 CU settles it.
2. Can the bare-metal driver get 40 CU without ever touching the driver-side
   `max_cu_per_sh`? **Yes in principle**: our decode hardcodes the part topology
   (10 CU/SH, 2 SE x 2 SH) and reads the fuse we cleared, so it reports 40 where
   the kernel reports 24 (`amd_mmio.asm` + `test_cu_decode`, host-tested).
   Unconfirmed on silicon because no queue has run.
3. ~~Which init path is shortest from UEFI: PSP bootloader vs RLC autoload?~~
   **Answered**: neither is an option — the PSP's `LOAD_IP_FW` is the only path.
4. Is SDMA usable at all on this board without the navi12 microcode? Still open,
   and now lower priority: our path needs no SDMA (copies are CPU-side).
5. Exact GTT aperture the loader should expose to the GGUF streamer. Open; §0b
   bounds it at "whatever we map", and Cycle E in the plan measures it.

## 8. MQD (AQL queue) build spec - offset-resolved, ready to implement

Source: `struct v10_compute_mqd` (drivers/gpu/drm/amd/include/v10_structs.h) and
`gfx_v10_0_compute_mqd_init()` (gfx_v10_0.c), cross-checked against KFD's
`init_mqd`/`update_mqd` in `kfd_mqd_v10.c`.

**Correction (2026-12-09).** The offsets in this table used to be 4 bytes low
from `compute_pipelinestat_enable` onward (the old table claimed the HQD window
starts at 0x1FC). That was wrong: `amd_hqd_load` therefore copied the 56-register
HQD window from 4 bytes early, so **every** value the CP received was shifted by
one field - the first register got a reserved word. The table below is re-derived
by walking the struct declaration (no skipped members; total size 0x800 = 2048
bytes = 512 dwords) and `tests/amd_driver_smoke.asm::test_mqd_offsets` now pins
every entry against it.

| field | off | value |
|---|---|---|
| `header` | 0x000 | `0xC0310800` |
| `compute_pipelinestat_enable` | 0x02c | 1 |
| `compute_static_thread_mgmt_se0..3` | 0x05c..0x06c | `0xffffffff` |
| `compute_misc_reserved` | 0x080 | 3 |
| `cp_mqd_base_addr_lo/hi` | 0x200/0x204 | MQD GPU VA |
| `cp_hqd_active` | 0x208 | 1 (enable queue) |
| `cp_hqd_vmid` | 0x20c | 0 |
| `cp_hqd_persistent_state` | 0x210 | `PRELOAD_REQ=1, PRELOAD_SIZE=0x53` |
| `cp_hqd_queue_priority` | 0x218 | 0 |
| `cp_hqd_quantum` | 0x21c | `EN=1, SCALE=1, DURATION=1` |
| `cp_hqd_pq_base_lo/hi` | 0x220/0x224 | ring GPU VA `>> 8` |
| `cp_hqd_pq_rptr` | 0x228 | 0 |
| `cp_hqd_pq_rptr_report_addr_lo/hi` | 0x22c/0x230 | rptr report GPU VA |
| `cp_hqd_pq_wptr_poll_addr_lo/hi` | 0x234/0x238 | wptr poll GPU VA |
| `cp_hqd_pq_doorbell_control` | 0x23c | doorbell offset, BIF_DROP for AQL |
| `cp_hqd_pq_control` | 0x244 | see below |
| `cp_hqd_ib_control` | 0x254 | `3 << MIN_IB_AVAIL_SIZE(20)` |
| `cp_hqd_iq_timer` | 0x258 | 0 |
| `cp_mqd_control` | 0x288 | `PRIV_STATE=1` |
| `cp_hqd_eop_base_addr_lo/hi` | 0x294/0x298 | EOP ring GPU VA `>> 8` |
| `cp_hqd_eop_control` | 0x29c | `ffs(eop_bytes/4)-2`, capped at 0xA |
| `cp_hqd_aql_control` | 0x2d4 | `CONTROL0=1` for an AQL queue |
| `cp_hqd_pq_wptr_lo/hi` | 0x2d8/0x2dc | 0 |

**The HQD register window** that `amd_hqd_load` copies is
`cp_mqd_base_addr_lo` .. `cp_hqd_pq_wptr_hi` = **MQD + 0x200, 56 dwords**.

`CP_HQD_ACTIVE` is inside that window (index 2) but must be written **last**:
amdgpu's `kgd_hqd_load` programs the whole block and then does "Enable the
queue" as its final `WREG32`. Activating a queue whose base/control/EOP registers
are still unwritten asks the CP to fetch from a half-programmed descriptor, so
`amd_hqd_load` skips index 2 in the copy loop and writes it afterwards.

`cp_hqd_pq_control` per KFD `update_mqd`:

```
pq_control  = 5 << RPTR_BLOCK_SIZE(8)          ; = 0x500
pq_control |= ffs(queue_bytes/4) - 2           ; QUEUE_SIZE field, bits[5:0]
              ; 4096-byte ring -> ffs(1024)=11 -> 9
if AQL:
  pq_control |= NO_UPDATE_RPTR(27) | 2<<SLOT_BASED_WPTR(18) | QUEUE_FULL_EN(14)
```

so a 4096-byte AQL ring is `0x500 | 9 | ...AQL bits`. Note `RPTR_BLOCK_SIZE` is
**5** for KFD's user AQL builder - an earlier note here had those two fields
swapped.

**Divergence with the live queue (2026-12-10).** The only live queue on this board
is the PM4 KIQ ring, and it holds `RPTR_BLOCK_SIZE = 9`
(`CP_HQD_PQ_CONTROL = 0xf030890a`), because the KMD path computes
`order_base_2(4096/4) - 1 = 9` rather than KFD's hardcoded 5. Both are in the
kernel; only one is in a live register dump. If the queue activates but never
fetches, `RPTR_BLOCK_SIZE = 9` is a one-constant, one-boot test - see
[`reference/linux-ground-truth/hqd-aql.md`](reference/linux-ground-truth/hqd-aql.md).

**Write-pointer units (fixed 2026-12-09).** For an AQL queue the hardware write
pointer counts **64-byte packets**, not dwords: KFD's `load_mqd` passes
`wptr_shift = 4` for `KFD_QUEUE_FORMAT_AQL` and 0 for PM4 ("AQL write pointer
counts in 64B packets, PM4/CP counts in dwords"). `amd_aql_submit` takes a dword
offset and now shifts right by 4 before writing `CP_HQD_PQ_WPTR_LO`, so one
64-byte dispatch packet advances the field by 1. Writing the dword offset
instead would tell the CP the queue was many packets ahead of where it really is,
so it would never fetch the packet.

Then: `amd_hqd_load(mqd + 0x200, queue_mask)` to push the window into the HQD,
and invalidate the queue's VMID via `amd_vm_invalidate`.

**Implemented** in `amd_aql.asm` (values from KFD `kfd_mqd_manager_v10.c`, which
is authoritative for gfx10 AQL). The driver uses the doorbell-less path: the MQD
has `DOORBELL_EN=0` and submit writes `CP_HQD_PQ_WPTR_LO/HI` over MMIO, avoiding
the doorbell aperture entirely (good for bare metal). NB: KFD also sets
`PQ_CONTROL.NO_UPDATE_RPTR`, `SLOT_BASED_WPTR=2`, `QUEUE_FULL_EN`, and
`DOORBELL_BIF_DROP`; these are encoded in the builder.

Remaining unknowns for the implementation (check on hardware): the exact
`cp_hqd_pq_control` QUEUE_SIZE encoding for the chosen ring size, and whether
`cp_hqd_aql_control.AQL_ENABLE` alone switches the queue to AQL dispatch (vs the
KIQ path). `GFX10_MEC_HPD_SIZE` and `order_base_2` are in amdgpu's headers.

## Register BAR: it is BAR5, not BAR0 (found 2026-12-08)

The single most important addressing fact, and the one the bare-metal driver had
wrong until now. `amdgpu_device.c`:

```c
if (adev->asic_type >= CHIP_BONAIRE) {
        adev->rmmio_base = pci_resource_start(adev->pdev, 5);
        adev->rmmio_size = pci_resource_len(adev->pdev, 5);
```

So the GC/RLC/CP register window is **BAR5**. On the BC-250 that is the 512 KiB
non-prefetchable window at `0xfe800000`:

| BAR | size | what it is |
|---|---|---|
| 0 | 256 MiB, prefetchable (`0xc0000000`) | framebuffer / VRAM aperture; the firmware's `BOOTFB` sits at its start (`c0000000-c02fffff`) |
| 2 | 2 MiB, prefetchable (`0xd0000000`) | doorbell / other window |
| 5 | 512 KiB, non-prefetchable (`0xfe800000`) | **register window — everything in `amd_regs.inc` is relative to this** |

Consequence of using BAR0 (what the driver did): every `amd_rreg32`/`amd_wreg32`
landed inside the VRAM aperture. Reads returned zeros/VRAM content, writes were
dropped, so the RLC ucode load and every poll were no-ops. That is a much better
explanation for "the RLC never comes up" than the SMU-handshake hypothesis, and
it also means the "CC_GC_SHADER_ARRAY_CONFIG=0xffe00000" figure in the runbook
was only ever observed through `umr` on Linux, never by our own image.

### Reading registers from Linux does not work on this board

Two attempts, both blocked:

- `/dev/mem` → `EPERM` (`IO_STRICT_DEVMEM`).
- `/sys/bus/pci/devices/0000:01:00.0/resourceN` → `pread` gives `EIO`, `mmap`
  gives `EINVAL`, for every BAR. While the firmware framebuffer still owns the
  start of BAR0 the `pci_iomap()` inside the sysfs read path fails; later, with
  amdgpu loaded, reads either fail the same way or return a zero-filled page.

So register dumps come from the image itself, which has direct MMIO access by
construction. `bc250/tools/pci_regdump.py` is kept for the cases where the sysfs
path does work, but the bring-up marker/dump path is authoritative.

## First silicon register truth, from the image itself (2026-12-08)

Dumped by `amd_reg_dump` at three points in the bring-up (`\LLMR1/2/3.DAT`,
decoded with `bc250/tools/decode_regdump.py`). This is the first register data
this project has taken on the hardware with our own code.

**Cold state (after MMIO bind, before any write)**

| register | value | reading |
|---|---|---|
| `CC_GC_SHADER_ARRAY_CONFIG` | `0xfff80000` | inactive WGP = `0xfff8` → **3 WGP per shader array = 24 CU**. The board *ships* fused to 24 CU |
| `SPI_PG_ENABLE_STATIC_WGP_MASK` | `0xffff` | all WGP nominally enabled at the SPI |
| `RLC_PG_ALWAYS_ON_WGP_MASK` | `0x3` | 2 WGP always-on |
| `RLC_CNTL` | `0` | RLC not enabled |
| `RLC_CGCG_CGLS_CTRL` | `0x0001003c` | CG enabled by firmware |
| `RLC_GPM_STAT` | `0x00f40016` | `GFX_POWER_STATUS=1`, `GFX_CLOCK_STATUS=1`, `RLC_BUSY=0`, `RLC_EXEC_ROM_CODE=1` → **RLC powered, clocked, idle, running ROM** |
| `CP_ME_CNTL` | `0x15000000` | ME/PFP/CE all halted |
| `CP_MEC_CNTL` | `0x50000000` | MEC in reset/halt |
| `CP_MAX_CONTEXT` | `7` | firmware already programmed it |
| `GCVM_CONTEXT0_CNTL` | `0x007ffe80` | VM context block alive |
| `RLC_GPM_UCODE_ADDR/DATA` | `0xffffffff` | write-only ports; readback is meaningless |

**Answers this gives**

- **The 24-vs-40 CU question is settled at the fuse level**: cold, the CC mask
  reports 3 WGP/array (24 CU). The 40-CU unlock is not "restoring" 40 CU that were
  always there — it overrides a genuinely fused 24-CU part. Whether the extra CUs
  execute correctly is still open, but the intent of the community patch is now
  principled.
- **Register writes demonstrably land** at BAR5: after stage 1 the same registers
  read `CC=0xffe00000` (5 WGP/array), `SPI=0x1f`, `RLC_PG_ALWAYS_ON_WGP_MASK=0x1f`,
  and after stage 2 `RLC_CGCG_CGLS_CTRL=0`, `RLC_PG_CNTL=0`. 40 CU masks are live.
- **The RLC is not power/clock gated**, so a gated RLC cannot be the reason the
  ucode port stalls. It sits in ROM code with `RLC_BUSY=0`.

**Therefore:** the DIRECT ucode load stalls because the RLC's ucode-load path is
not armed by anything we do — consistent with the hardware design intent, where
the PSP (already running, `psp_v11_0_8`) loads RLC and everything downstream.
The next question is answered by forcing the kernel onto the same path, see
"Reference trace: forcing amdgpu's load type" below.

## Reference trace: forcing amdgpu's load type (2026-12-08)

The kernel can be told which firmware-load path to use, which turns it into an
oracle on the *same silicon*:

```
Linux-amdgpu-direct     amdgpu.fw_load_type=0    # force direct (no PSP)
Linux-amdgpu-backdoor   amdgpu.fw_load_type=3    # RLC backdoor autoload
```

Both are normal Linux boots (no wedge risk); the entries live in `bc250-cycle.sh`.

**`fw_load_type=0` (direct) result**

```
amdgpu: register mmio base: 0xFE800000      <-- BAR5, confirms the fix above
amdgpu: register mmio size: 524288
amdgpu: detected ip block ... (common, gmc_v10_0, ih_v5_0, dm, gfx_v10_0, sdma_v5_0)
amdgpu_ring_test_helper: ring kiq_0.2.1.0 test failed (-110)
amdgpu: hw_init of IP block <gfx_v10_0> failed -110
amdgpu: probe with driver amdgpu failed with error -110
```

Two things follow:

1. There is **no SMU (mp0) IP block** on this board, and no PSP SOS load is
   attempted in direct mode — so `amdgpu_pm_load_smu_firmware()` is a no-op here.
   The "SMU must be loaded first" theory cannot be exercised through the kernel.
2. `gfx_v10_0_rlc_resume` (the direct branch we ported) **does not error** — the
   failure is later, in the CP/KIQ ring test. But `rlc_load_microcode` **never
   verifies anything**: it writes the ucode stream and returns 0. Posted writes to
   a port that is not draining are silently dropped, so the kernel "succeeds" at
   the load and only discovers the truth when the CP never answers.

Our own image stalls *inside* the first 1024 dwords of the same stream, because
bare metal writes are followed by more writes until the posted-write credits run
out, and the port never completes. Same root cause, different symptom: the RLC's
GPM ucode port is not draining.

**Conclusion so far:** the direct RLC load is not a viable path on this silicon.
Either the PSP (already running as `psp_v11_0_8`) loads the RLC, or the RLC needs
something we have not found to arm its ucode port. That is the decision point.

## Cold vs working: the reference table (2026-12-08)

`bc250/reference/amdgpu-postinit.json` is a dump of the same 30 registers taken
while amdgpu had the GPU fully up (`card1`, `renderD128`, KIQ ring live, using
`amdgpu.fw_load_type=3`). Compare against `\LLMR1.DAT` from our bare-metal run:

| register | cold (bare metal) | working (amdgpu + PSP) |
|---|---|---|
| `CC_GC_SHADER_ARRAY_CONFIG` | `0xfff80000` (24 CU) | `0xffe00000` (40 CU) |
| `SPI_PG_ENABLE_STATIC_WGP_MASK` | `0xffff` | `0x1f` |
| `RLC_PG_ALWAYS_ON_WGP_MASK` | `0x3` | `0x1f` |
| `CP_ME_CNTL` | `0x15000000` (halted) | `0x0` (running) |
| `CP_MEC_CNTL` | `0x50000000` | `0x0` |
| `CP_DEVICE_ID` | `0x0` | `0x1` |
| `CP_MAX_CONTEXT` | `0x7` | `0x7` |
| `GCVM_CONTEXT0_CNTL` | `0x007ffe80` | `0x007ffe01` (enabled) |
| `GCVM_CONTEXT0_PT_LO32` | `0x0` | `0x6fe00001` (live page table) |
| `RLC_CNTL` | `0x0` | `0x1` (enabled) |
| `RLC_SPM_MC_CNTL` | `0x0` | `0xf` (vmid 15 - our value is right) |
| `RLC_GPM_STAT` | `0x00f40016` | `0x00b40016` |
| `RLC_RLCS_BOOTLOAD_STATUS` | `0x0` | **`0x0`** |
| `RLC_CSIB_LENGTH` | `0x0` | `0x3b5` |

Two results that change the code:

- **`RLC_GPM_STAT[22]` (`RLC_EXEC_ROM_CODE`) is the RLC success criterion**: 1 in
  ROM (no ucode), 0 when loaded microcode runs. Bring-up now writes marker
  `0x841` (microcode running) or `0x842` (still in ROM) right after `rlc_start`.
- **`RLC_RLCS_BOOTLOAD_STATUS` is 0 even on a working GPU.** The old stage-5 wait
  on `BOOTLOAD_COMPLETE` was wrong; it is now diagnostic-only (and this is proof,
  not a guess).

## The working RLC path, from the board's own kernel source (2026-12-08)

This replaces the earlier "PSP autoload / LOAD_TOC" reading, which was a
misdiagnosis. The authoritative chain:

| fact | source |
|---|---|
| part is `CHIP_CYAN_SKILLFISH` `0x13FE` | `amdgpu_drv.c` PCI table |
| `0x13FE` sets `AMD_APU_IS_CYAN_SKILLFISH2` | `amdgpu_device_init_apu_flags()` |
| `IP_VERSION(11,0,8)` then sets `autoload_supported = false` | `psp_early_init()` |
| the 11.0.8 funcs table has no `init_microcode` | `psp_v11_0_8.c` |
| `psp_init_microcode()` is a macro that returns 0 when the op is NULL | `amdgpu_psp.h` |
| no `init_microcode` => no SOS => `toc.start_addr` NULL => no `LOAD_TOC` | `psp_tmr_init()` |
| `autoload_supported` false => `psp_rlc_autoload_start()` never called | `psp_load_non_psp_fw()` |
| path is `SETUP_TMR` -> `LOAD_IP_FW` -> `rlc.start()` | `psp_load_fw()` + `gfx_v10_0_rlc_resume()` |

**Live confirmation on the board** (`/sys/kernel/debug/dri/0000:01:00.0/amdgpu_firmware_info`, saved as `reference/amdgpu-firmware-info-2026-12-08.txt`):
`SOS feature version: 0`, `TOC feature version: 0`, and the gfx image versions
match our blobs (PFP `0x94`, ME `0x63`, CE `0x25`, RLC `0x0d`, MEC `0x90`,
SDMA `0x34`).

**The concrete bug this exposed.** Our `SETUP_TMR` payload was `{lo,hi,size}`;
amdgpu's `psp_prep_tmr_cmd_buf()` also writes `bitfield.virt_phy_addr = 1` and
`system_phy_addr_lo/hi`. The TMR was also only page-aligned, while amdgpu uses
`PSP_TMR_ALIGNMENT` (1 MiB). Either can make the PSP place the IP image at the
wrong TMR base; the `LOAD_IP_FW` bus wedge is consistent with that. Both are
fixed; `RLC_GPM_STAT[22]` in the working state is `0` with `RLC_CNTL[0] = 1`,
which the bring-up now targets directly.

**Host tests** (no board needed):

* `tests/amd_driver_smoke.asm` — byte-checks `SETUP_TMR` (including
  `virt_phy_addr`/`system_phy_addr`) and `LOAD_IP_FW`. Proven to fail when the
  new fields are removed.
* `tests/amd_psp_sim.asm` — a synthetic BAR5 + PSP command state machine + RLC
  model that runs the real `amd_gpu_bringup` in PSP mode, prints a verbose MMIO
  trace, and asserts this whole sequence. Run `make amd-tests` in
  `00-engine/baremetal`.

**Live PSP capture.** `tools/psp_capture/` is a kprobe module on
`psp_cmd_submit_buf` for capturing the kernel's real command stream. A driver
rebind is not a trigger on this board (every bind hangs the host — see the
akandr `rebind-recovery` logs); the module must load ahead of amdgpu.

## RLC is up on silicon (2026-12-09)

The definition of done for this stage was `RLC_GPM_STAT[22] == 0` with
`RLC_CNTL[0] == 1`, reached from our own UEFI code. Measured on the board,
`\LLMR3.DAT` decoded:

```
RLC_CNTL              0x00000001   RLC_ENABLE_F32 = 1
RLC_GPM_STAT          0x00b40016   bit22 (RLC_EXEC_ROM_CODE) = 0
RLC_SPM_MC_CNTL       0x0000000f   SPM VMID 15 (unmapped)
```

Cold it reads `RLC_CNTL=0`, `RLC_GPM_STAT=0x00f40016`; the working Linux GPU reads
exactly `0x00b40016`. So the loaded microcode is running, not the ROM.

### What it took

The command stream was never the problem. A live kprobe capture of the working
kernel (`reference/psp-kernel-trace-2026-12-09.txt`) showed our sequence already
matched it field for field: `SETUP_TMR {0xf41f800000, 0x400000,
virt_phy_addr=1}` then `LOAD_IP_FW` in enum order (SDMA0/1, CP_CE, CP_PFP,
CP_ME, CP_MEC1, MEC1_JT, CP_MEC2, MEC2_JT, RLC_G), no `LOAD_TOC`, no
`AUTOLOAD_RLC`. Everything that failed was **local code**, found by making the
bring-up report precisely where it stopped:

| # | bug | how it showed |
|---|---|---|
| 1 | `amd_boot_marker` tested `rax` after `call hex`/`nl`, which clobber them | marker Open failures went unnoticed |
| 2 | `rep movsd` ran with `rdi` = the marker id (markers clobber `rdi`) | firmware copy faulted; markers `0x8ec` then silence |
| 3 | `add rsi, qword [rsp+24]` read `ucode_offset` **and** `ucode_crc` (dword at +24, crc at +28) | source pointer `~0x76a26100_...` out of range |
| 4 | bring-up pool was 512 KiB but `driver_alloc` reserves a **2 MiB-aligned size** for GTT, so every queue allocation returned 0 (MQD/ring/EOP/rptr = VA 0) | new host test `test_queue_pool` |
| 5 | a per-blob marker inside the map loop clobbered `rsi`/`rcx`, corrupting the VA/len given to `amd_gpuvm_map_range` | the "failing VA" looked plausible but was garbage |

Lessons that are now enforced by the harness:
- Marker stubs in `tests/amd_psp_sim.asm` clobber `rdi/rsi/rcx/rdx/rax` exactly
  like the real one (which does ESP file I/O and only preserves `rbx`, `r12-r15`),
  so calling a marker with live caller-saved state is caught on the host.
- `tests/amd_driver_smoke.asm` pins the queue allocation sizes and the
  GPUVM map+walk round trip.

### Still open

Stage `0x14` — the GPUVM identity-map of the queue structures — is the current
frontier, downstream of the two fixes above. Stage 10 (CP enable) passes;
`CP_STAT` reads 0 and `GRBM_STATUS` shows no CP busy.

