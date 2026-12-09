# `baremetal/drivers/amd_gfx1013/` — AMD BC-250 (gfx1013) bare-metal GPU driver

Implements the 8-function HAL contract from `baremetal/hal/gpu_ops.inc` for the
AMD Cyan Skillfish (`gfx1013`) APU found in the BC-250, targeting **bare metal**
(UEFI, no Linux, no ROCm, no Vulkan).

## Files

| file | contents |
|---|---|
| `amd_regs.inc` | Register map with verified provenance (IP bases from the live `IP_DISCOVERY`, local offsets from `gc_10_1_0_offset.h`); `bits 64`/`default rel`/`api` macro for standalone assembly |
| `pci_ids.inc` | `gpu_pci_id_table` entry for `1002:13fe` in the 24-byte PIC-safe format |
| `amd_mmio.asm` | `amd_mmio_init`, `amd_rreg32`, `amd_wreg32`, `amd_poll32`, `amd_select_se_sh`, `amd_broadcast_all`, `amd_popcount`, `amd_detect_cu_config` |
| `amd_gpuvm.asm` | gfx10 4-level GPUVM arena: `amd_gpuvm_init`, `amd_gpuvm_map`, `amd_gpuvm_map_range`, `amd_gpuvm_walk` (4 KiB leaves) |
| `amd_hal.asm` | `driver_init_hw/alloc/dma_copy/submit_compute/wait_u64/fill_launch/query_telemetry`, `amd_aql_dispatch`, `m2_zero`/`m2_rm_control` HUD shims |
| `amd_fw.asm` | amdgpu firmware header parser (`amd_fw_parse`) + `AMD_FW.BIN` container lookup (`amd_fw_container`); verified against the real BC-250 blobs |
| `amd_cp.asm` | CP microcode loader (`amd_cp_load_pfp/ce/mec1/mec2`), ported from `gfx_v10_0_cp_gfx_load_*_microcode` |
| `amd_rlc.asm` | RLC ucode load / start / stop / disable CG+PG / autoload-wait / CSIB |
| `amd_vm.asm` | GPUVM context attach + TLB invalidate (`amd_vm_attach/invalidate`), CP enable (`amd_cp_enable`, incl. the GRBM_CNTL/MEC unhalt that gfx_v10_0 does first), shader memory model (`amd_sh_mem_init`), MEC/HQD AQL block load (`amd_hqd_load`) |
| `amd_aql.asm` | `v10_compute_mqd` builder (`amd_mqd_init`), queue setup (`amd_aql_setup`), doorbell-less submit (`amd_aql_submit`), packet placement + dispatch (`amd_kernel_dispatch`) |
| `amd_psp.asm` | PSP (MP0 mailbox) GPCOM ring + `SETUP_TMR` / `LOAD_IP_FW` / `LOAD_TOC`(unused) / `AUTOLOAD_RLC`(unused); `amd_psp_load_cur` selects the ucode / ucode-minus-JT / JT section of an image |
| `amd_lowmem.asm` | `EFI_ALLOCATE_MAX_ADDRESS` allocation for the PSP's 512 MiB GART aperture (`amd_alloc_low`, `amd_alloc_low_aligned`) |
| `amd_m2.asm` | The M2 gate, opt-in on `\LLMM2`: `amd_m2_prepare` (alloc + map image/kernarg/result/completion, SH_MEM, descriptor lookup), `amd_m2_run` (dispatch, bounded wait, readback), `amd_kern_find` (GFXK lookup by name) |
| `amd_bringup.asm` | `amd_gpu_bringup(ctx)` — wires all primitives in order, returns a stage code (0 = ok). Bisect switches `\LLMSTOP10/11/12` stop after a chosen stage |
| `amd_probe.inc` | `gpu_probe` for the UEFI loader; PCI enable, CU/telemetry printout |
| `amd_data.inc` | Console strings, included in the loader's data region |

State lives in `baremetal/state.inc` under `%ifdef GPU_TARGET_GFX1013`
(`amd_bar0`, `amd_cu_info`, `amd_gpuvm_desc`, `amd_usable_fb_size`, `amd_aql_*`).
These files are **include-only** (`DRIVER_SRCS` is empty); they are assembled as
part of `loader.asm`. An `AMD_STATE_EXTERN` define exists if a standalone
`libgpu.so` object set is ever wanted.

## Bring-up status (honest)

**On BC-250 silicon**, reached from this code with no OS:

* the PSP GPCOM ring works and processes our commands;
* all seven IP images are loaded through `LOAD_IP_FW`;
* **the RLC runs loaded microcode**: `RLC_CNTL[0] == 1` and
  `RLC_GPM_STAT[22] == 0` (`0x00b40016`), register-for-register the same as the
  working Linux GPU;
* CP enable passes (`CP_STAT == 0`, `GRBM_STATUS` shows no CP busy).

**Not yet on silicon** — the frontier, in order: the GPUVM identity-map of
firmware + queue memory (stage 10b), GPUVM attach (11), the AQL queue load (12),
and the M2 gate (one kernel dispatched, result read back). All of that code
exists and is host-tested; see `bc250/plans/2026-12-09-board-cycle-plan.md` for
the ordered cycles, expected markers and failure decision trees.

Host tests: `make amd-tests` runs `../tests/amd_driver_smoke.asm` (driver logic
against a synthetic BAR5, incl. the MQD layout, the M2 prepare phase and the
bisect switches) and `../tests/amd_psp_sim.asm` (a PSP + RLC model that drives
the real bring-up asm and asserts the command sequence). `../tests/reg_offsets.py`
validates 59 register defines against `gc_10_1_0_offset.h`.

Required firmware (stage from the ESP): `cyan_skillfish2_{pfp,me,ce,mec,rlc,sdma,sdma1}`,
packed into `AMD_FW.BIN` by `tools/amd_fw_pack.py`. (`mec2` is not shipped for
this part and is not loaded; the MEC1 pipes cover compute.) The PSP (`11.0.8`)
is already running when the image starts - no SOS load is needed - and the TMR
is placed at the same address the kernel uses (`0xf41f800000`, 4 MiB).

See `bc250/TODO.md` (P0 items) and `bc250/RESEARCH.md` for the register sequences
and community references (`gfx_v10_0.c` in `bc250-community/kernel_refs/`).
