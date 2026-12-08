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
| `amd_vm.asm` | GPUVM context attach + TLB invalidate (`amd_vm_attach/invalidate`), CP enable (`amd_cp_enable`), CP max-context, MEC/HQD AQL block load (`amd_hqd_load`) |
| `amd_aql.asm` | `v10_compute_mqd` builder (`amd_mqd_init`), queue setup (`amd_aql_setup`), doorbell-less submit (`amd_aql_submit`), packet placement + dispatch (`amd_kernel_dispatch`) |
| `amd_bringup.asm` | `amd_gpu_bringup(ctx)` — wires all primitives in order, returns a stage code (0 = ok) |
| `amd_probe.inc` | `gpu_probe` for the UEFI loader; PCI enable, CU/telemetry printout |
| `amd_data.inc` | Console strings, included in the loader's data region |

State lives in `baremetal/state.inc` under `%ifdef GPU_TARGET_GFX1013`
(`amd_bar0`, `amd_cu_info`, `amd_gpuvm_desc`, `amd_usable_fb_size`, `amd_aql_*`).
These files are **include-only** (`DRIVER_SRCS` is empty); they are assembled as
part of `loader.asm`. An `AMD_STATE_EXTERN` define exists if a standalone
`libgpu.so` object set is ever wanted.

## Bring-up status (honest)

Implemented and host-unit-tested (`../tests/amd_driver_smoke.asm`):
BAR0 MMIO, CU/WGP decode, 40 CU unlock programming, GPUVM map/walk, coherent +
GTT bump allocation, DMA memcpy, AQL packet construction, telemetry decode
(THM/GRBM), HUD shims, firmware header parsing (`../tests/amd_fw_parse_test.asm`
against the real blobs), and the PFP/CE/MEC CP microcode load register sequence.

**Not implemented** — `driver_init_hw` stops here and returns 0:
PSP firmware load, RLC/MEC init, HQD queue programming, AQL queue enable, and
GPUVM attachment to a VMID. So no kernel can be dispatched to the GPU yet.

Required firmware (stage from the ESP):
`cyan_skillfish2_{pfp,me,ce,mec,mec2,rlc,sdma,sdma1}.bin`. The PSP (`11.0.8`) is
already running (platform firmware; 4 MiB TMR at `0xf41f800000`).

See `bc250/TODO.md` (P0 items) and `bc250/RESEARCH.md` for the register sequences
and community references (`gfx_v10_0.c` in `bc250-community/kernel_refs/`).
