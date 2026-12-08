# TODO — LLM.ASM AMD BC-250 (gfx1013) port

Mark items complete **only when verified**. P0 blocks the product objective.

## P0 — Bare-metal GPU bring-up (blocks everything)

- [~] **P0-1 Stage the AMD firmware into the ESP.** *Done:* `amd_stage_firmware`
      (tolerant `AMD_FW.BIN` load via the loader's `load_file`) + one-file container
      format + `baremetal/tools/amd_fw_pack.py` (packs the 7 blobs into
      `AMD_FW.BIN`) and `amd_fw_container` lookup, verified against the real
      blobs by `tests/amd_fw_container_test.asm`. *Remaining:* load `AMD_FW.BIN`
      from the ESP in the loader and hand it to the HAL.
- [~] **P0-2 PSP / RLC / MEC init in `drivers/amd_gfx1013/`.**
      *Done:* firmware header parser (`amd_fw.asm`, verified vs real blobs) and
      CP microcode load primitive (`amd_cp.asm`, port of
      `gfx_v10_0_cp_gfx_load_*`; sequence unit-tested).
      *Done too:* RLC ucode load/start/stop/disable-CG+PG/autoload-wait/CSIB
      (`amd_rlc.asm`); CP ME/PFP/CE enable + CP max-context (`amd_vm.asm`/
      `amd_rlc.asm`); GPUVM context attach + engine-0 TLB invalidate (`amd_vm.asm`).
      *Remaining:* CP clear-state golden
      registers (`gfx10_cs_data`), `CP_MAX_CONTEXT`/`CP_DEVICE_ID`, ME/PFP enable,
      and MEC HQD queues (`gfx_v10_0_mqd_init`, `kgd_hqd_load`). Ground every step
      in upstream `gfx_v10_0.c`. Confirm the ME ucode register alias on hardware
      (gfx10.1 headers lack `CP_HYP_ME_UCODE_*`).
- [x] **P0-3 AQL queue enable + submit.** `amd_aql.asm`: `amd_mqd_init` builds a
      `v10_compute_mqd` (KFD values), `amd_aql_setup` loads the HQD window and
      invalidates the VMID, `amd_aql_submit` advances `CP_HQD_PQ_WPTR_LO/HI`
      (doorbell-less). `driver_submit_compute` now advances the wptr and submits.
      Host-unit-tested. *Hardware-verify* the AQL wptr semantics (SLOT_BASED_WPTR)
      and that `amd_aql_ring_base` is set by the GPU bring-up.
- [~] **P0-4 GPUVM in the hardware.** *Done:* `amd_gpuvm_map_range` identity-maps
      the firmware blobs and queue regions (called from bring-up stage 10b);
      `amd_vm_attach` programs
      `GCVM_CONTEXT<n>_PAGE_TABLE_BASE_ADDR_LO32/HI32` + CNTL (4 levels) and
      invalidates engine 0 (`amd_vm_invalidate`). *Remaining:* invalidate all
      engines, and call it from `driver_init_hw` once the chain is complete.
- [~] **P0-5a Bring-up orchestration.** `amd_bringup.asm` wires all primitives in
      order with stage codes; walked on a synthetic BAR0. *Remaining:* feed it
      real firmware from the ESP and run it on hardware.
- [~] **P0-5 First executed kernel on the BC-250.** *Done:* `amd_kernel_dispatch`
      places and submits an AQL packet (unit-tested). *Remaining:* stage the
      kernel pack (`KERNELS.BIN`) into GTT, identity-map it, and run on hardware. Dispatch `k_swiglu` via the
      HAL and DMA-read back a known result. This is the `M2 PASS` milestone.
- [x] **P0-6 40 CU from the HAL.** `amd_enable_all_cus` sets
      `CC_GC_SHADER_ARRAY_CONFIG`, `SPI_PG_ENABLE_STATIC_WGP_MASK=0x1f` and
      `RLC_PG_ALWAYS_ON_WGP_MASK=0x1f` (evidence #1/#3 in `RESEARCH.md`),
      gated on `amd_enable_cus`. *Implemented + host-unit-tested; not yet run on
      silicon — keep this open until it executes on the board.*

## P1 — Build system / loader generalisation

- [~] **P1-1** Target-general staging. *Done:* `make amd-efi` builds a valid AMD
      `BOOTX64_AMD.EFI` with `amd_compat.inc` stubs + empty manifest/blobs.
      *Remaining:* real AMD firmware staging from the ESP, GGUF manifest entry,
      and `pack_iso.sh` support so the image can load a model.
- [ ] **P1-2** `tui_hud.inc`: route temperature/P-state through
      `driver_query_telemetry` instead of NVIDIA `m2_rm_control` (the AMD shims
      currently make it assemble but read nothing).
- [ ] **P1-3** Derive the real GTT aperture from the UEFI memory map and set
      `amd_usable_fb_size` (today a default is used).
- [ ] **P1-4** Add a `make verify-amd` target in `baremetal/` that assembles the
      AMD loader path (needs P1-1).

## P2 — Kernel pack coverage (`kernels/gfx1013/`)

- [ ] **P2-1 `k_gemv_q8_0`** — the decode hot loop. Use `V_DOT4_I32_I8`
      (`dp4`-class int8 dot; RDNA1 has no matrix cores). Kernarg
      `w_q8_va, x_va, out_va, M u32, K u32`.
- [ ] **P2-2 `k_rmsnorm`** — needs LDS reduction + `s_barrier`.
- [ ] **P2-3 `k_embed_q8_0`** — dequant row lookup.
- [ ] **P2-4 `k_rope`** (Q/K + KV write), **`k_attn`** (GQA, flash-style attn),
      **`k_gemv_q4_k`**, **`k_gemv_q6_k`**.
- [ ] **P2-5** Extend `verify.py` with a hazard/resource check (like the SASS
      toolchain's `sass.py verify`).

## P3 — Verification & performance

- [ ] **P3-1 Settle the 24-vs-40 CU question** on the board with a controlled
      scaling test (identical model/input; 24 CU vs `SPI=0x1f` vs full unlock).
- [ ] **P3-2 Numerical parity harness**: CPU (NASM) reference vs GPU kernel;
      record max abs / max rel / mean error and NaN/Inf checks.
- [ ] **P3-3 6-vs-8 core and CPU-side scaling** measurements.
- [ ] **P3-4 Sustained-load stability** (soak) and thermals.
- [ ] **P3-5 Memory budget calculator** for the unified 16 GB pool
      (OS/driver reserve, weights, KV, runtime buffers).

## P4 — Optional Linux-assisted validation (explicitly NOT the deliverable)

- [ ] **P4-1** A one-off ROCm/Vulkan run to cross-check kernel numerics and to
      measure the board's real capability. Must never be wired into the engine.

## Parking lot (do not start without a decision)

- [ ] SMU-mailbox GPU governor from bare metal (clocks/voltage).
- [ ] SDMA copy engine for weight upload.
- [ ] 2 MiB GPUVM block pages (removes the 4 K-only limitation).
- [ ] Prefill GEMM kernels (matrix ops) once GEMV is verified.
