# PROJECT STATUS — LLM.ASM AMD BC-250 (gfx1013) Port

**Keep this file current.** It is the authoritative statement of where the port
stands. Update it at every meaningful milestone and commit it.

- **Phase:** 4 of 6 — bare-metal GPU init (PSP + RLC **done on silicon**; CP/queue next)
- **Milestone (2026-12-09):** the RLC runs loaded microcode from our own code with no
  OS. `RLC_CNTL[0]==1` and `RLC_GPM_STAT[22]==0` (`0x00b40016`), register-for-register
  the same as the working Linux GPU. Raw dumps: `reference/rlc-up-LLMR{1,3,5}.DAT`.
  Stage `0x14` (GPUVM identity-map of the queue structures) was fixed: a diagnostic
  marker inside the map loop clobbered `rsi`/`rcx`, so the mapping got a garbage VA.
  The bring-up now completes on silicon (marker `0xf000`).
- **Live-reference emulation (2026-12-10):** `bc250/emulation/` captures the
  working GPU's queue state with `umr` and diffs it against the driver field by
  field. 19 values are checked; it found two deviations that are now fixed
  (PT-base `VALID` bit, per-VM `SH_MEM_BASES`) plus one latent CRC-in-the-pointer
  bug in stages 6-8 that the host simulator caught. See `RESEARCH.md` §0c.
- **Register bible (2026-12-10, offline):** `bc250/reference/linux-ground-truth/`
  documents every block the driver touches — name → BAR5 dword → live value → cold
  value → what we write → the kernel statement that programs it — with the umr
  commands that reproduce the capture.
  `00-engine/baremetal/tests/reg_offsets.py` now checks **146** register facts
  (74 absolute offsets, 39 local offsets, 23 bitfields, 10 IP block bases) against
  the AMD headers and the live IP discovery table, **0 mismatches**,
  and fails on any define it cannot explain. That found and removed a bogus
  `CP_HQD_ACTIVE` offset (`0x0e77`) and a `CP_MEC_RS64_CNTL` define for a register
  gfx10 does not have.
- **M2 gate state (2026-12-10):** the bring-up completes on silicon (marker
  `0xf000`). The M2 gate (one AQL kernel + readback) fails with a completion
  timeout. Decisive evidence: the queue goes **ACTIVE** with our ring base and our
  `PQ_CONTROL`, our `CP_HQD_PQ_WPTR_LO` write **lands**, and `CP_HQD_PQ_RPTR` stays
  0 — the CP never fetched. The reference says why, in kernel source: a MEC ring
  **requires a doorbell** (`gfx_v10_0_ring_set_wptr_compute()` writes nothing
  without one), so our MMIO `CP_HQD_PQ_WPTR_LO` submit is not a mechanism amdgpu
  has. The doorbell-free alternative is the CP's own wptr poller
  (`CP_PQ_WPTR_POLL_CNTL`) — but note that **amdgpu never sets that register's EN
  bit anywhere**, so it is an experiment, not a precedent. Both paths are in the
  tree behind flags: `\LLMDOORBELL` (BAR2, the supported route) and `\LLMPOLLER`.
  See `reference/submit-path.md`, which cites the kernel for every step.
- **Resolved offline (2026-12-10):** `RPTR_BLOCK_SIZE` is **5, not 9**. The 9 on the
  live queue belongs to a kernel PM4 ring (`gfx_v10_0.c:6991` computes
  `order_base_2(page/4)-1`); KFD's AQL user-queue builder sets 5
  (`kfd_mqd_v10.c:166`). We build a user AQL queue, so 5 is correct and changing it
  would have been a regression. The smoke test now asserts the whole 32-bit
  value (`0x08084509`, which live silicon also reported) plus `IB_CONTROL` and
  `EOP_CONTROL`. Whether stages 6-8 should run is now a flag (`\LLMCPUCODE`,
  default off, matching the kernel's PSP-mode behaviour).
- **MEC scheduling theory (2026-12-10, host-only):** the queue is described correctly
  and never scheduled. Three changes now sit behind flags, host-tested, un-deployed:
  `\LLMDEQUEUE` (dequeue from the MEC before loading - amdgpu-wddm M44/M58 says the MEC
  keeps a queue's fetch state *outside* `CP_HQD_*` across a halt, and our slot is the
  one Linux's KFD queues last programmed), `\LLMSLOT` (use ME1/pipe0/queue1 instead of
  queue0 for the same reason), and `\LLMQOS` (the six QOS/switch bits the working queue
  has, incl. `PQ_SWITCH_QOS_EN`). See `plans/2026-12-10-m2-scheduling-plan.md`.
- **Closed by measurement, 2026-12-10:** the wptr poller is off on a working system
  (`CP_PQ_WPTR_POLL_CNTL = 0`, `_CNTL1 = 0`); a doorbell alone does not wake a queue;
  the MEC does **not** need `MAP_QUEUES`/a KIQ first (amdgpu's own KCQ is brought up
  with direct HQD writes, `gfx_v10_0_kiq_init_queue()`); `RPTR_BLOCK_SIZE` stays 5 (9 is
  the kernel-PM4 formula); `mec2.bin` is byte-identical to `mec.bin` and there is no
  `CP_MEC2` firmware type at all (`psp_gfx_if.h`).
- **AQL packet audited against the HSA spec (2026-12-10):** two real defects fixed -
  `setup` was 3 (dimensions) where a 1-D dispatch wants 1, and `reserved0` was left
  unwritten. Both are correctness, not the cause of the no-fetch: fetching never
  happened, so the packet was never read. `reference/aql-packet.md`.
- **Recovery gates (2026-12-10, offline):** the last power cycle was spent, so the
  rule is now **no GPU image is deployed until the board can recover itself**, and
  that is checked mechanically rather than remembered. `bc250-cycle.sh safe-default
  on` makes the amdgpu-free entry the bootloader default with
  `remember_last_entry: no`, so recovery no longer depends on the payload writing
  an EFI variable before it touches the GPU (a fault before that write looped the
  image forever). `bc250-preflight.sh` fails on any missing piece, including a
  watchdog that has never been *observed* to fire; `bc250-deploy.sh` refuses to
  deploy unless it passes; `bc250-guard.service` re-asserts the invariants every
  boot. The logic is itself tested offline — `bc250/tools/test-recovery.sh`, 10
  fixtures, which found a real hole in the first version of the amdgpu check.
  Protocol and reasoning: `HARDWARE_LOG.md` (preamble).
- **Audit (2026-12-09, offline):** twelve defects found and fixed, including
  every MQD offset being 4 bytes low (the HQD window starts at 0x200, not 0x1FC),
  the AQL write pointer being written in dwords instead of 64-byte packets, the
  queue being enabled before its register block was programmed, and all
  system-RAM GPUVM mappings missing the SYSTEM PTE bit. See
  `plans/2026-12-09-board-cycle-plan.md` for the full list, the open gaps and the
  ordered cycle plan.
- **Branch:** `bc250-gfx1013`
- **Upstream commit:** `6d37993` (merged 2026-12-09; fork `fluid46/llm.asm`)
- **Latest commit:** see `git log -1 --oneline` on the branch

**Acceptance gates:** see [`ACCEPTANCE.md`](ACCEPTANCE.md) (G1 UEFI/Ring0 boot, G2 full
GPU inference, G3 1280x800 TUI, G4 memory budget are the initial gates).
- **Last updated:** 2026-12-10
- **Test board:** unreachable for this offline research session (`No route to host`),
  as it was at the end of the 2026-12-09 session. No boot-entry, reboot, voltage or
  BIOS change was made by this work; only files
  were copied into `/boot/efi/EFI/llm-asm-bc250/` (a spare directory, not a boot
  target). Re-check the board before any hardware run.

## Phase map

| # | Phase | State |
|---|---|---|
| 1 | Audit upstream + read `PORTING_GPU.md` | ✅ done |
| 2 | Hardware discovery + community research on the live board | ✅ done (see `RESEARCH.md`) |
| 3 | Bare-metal GPU HAL + native ISA kernel pack | 🟡 in progress |
| 4 | Bare-metal GPU init: PSP firmware → RLC → MEC → AQL | 🟡 PSP + RLC + CP enable + queue load all complete on silicon; the queue is never fetched (M2 gate) |
| 5 | Bare-metal end-to-end inference (GGUF → tokens, no Linux) | ❌ not started |
| 6 | 40 CU / 8 core exploitation, optimisation, benchmarks | ❌ not started |

## Completed and verified

- **Target manifest** `00-engine/targets/amd-gfx1013.mk` (additive; NVIDIA targets
  unaffected). `DRIVER_SRCS` empty (AMD driver is include-only).
- **Register ground truth** extracted and recorded (`RESEARCH.md`): IP bases from
  the live BC-250 `IP_DISCOVERY` (`umr -ddt`) cross-checked against
  `gc_10_1_0_offset.h`. GC base `0x1260`, so `CC_GC_SHADER_ARRAY_CONFIG` is at
  absolute dword `0x226f` — matching the community tooling.
- **Bare-metal GPU HAL** `00-engine/baremetal/drivers/amd_gfx1013/`:
  - `amd_regs.inc` — verified register map
  - `amd_mmio.asm` — BAR5 MMIO, SOC15 `GRBM_GFX_INDEX`/`GRBM_GFX_CNTL` instance select, CU/WGP decode
  - `amd_gpuvm.asm` — gfx10 4-level GPUVM page-table builder + walker
  - `amd_hal.asm` — the 8-function HAL contract, HSA AQL packet builder,
    GTT/coherent bump allocator, DMA memcpy, telemetry; NVIDIA-RM HUD shims
  - `amd_probe.inc`, `pci_ids.inc`, `amd_data.inc` — `gpu_probe`, PCI table, strings
  - `state.inc` — AMD state block (guarded by `-DGPU_TARGET_GFX1013`)
  - `loader.asm` — target-guarded driver `%include`s (NVIDIA path byte-identical)
- **Driver logic test** `baremetal/tests/amd_driver_smoke.asm`: passes (exit 0) on
  the dev host for popcount, CU decode (40/40 and 24-enum/40-dispatch), **40 CU
  unlock register programming**, GPUVM map/walk (incl. remap rejection and
  unmapped fault), telemetry decode, allocator.
- **GUEST/`-f bin` integration check** `baremetal/tests/amd_probe_binfmt.asm`:
  the AMD driver compiles in the loader's flat-binary form (no `global`, no
  `bits` directive) with stub loader symbols.
- **40 CU unlock in the HAL**: `amd_enable_all_cus` programs
  `CC_GC_SHADER_ARRAY_CONFIG`, `GC_USER_SHADER_ARRAY_CONFIG`,
  `SPI_PG_ENABLE_STATIC_WGP_MASK` and `RLC_PG_ALWAYS_ON_WGP_MASK` (gated on the
  `amd_enable_cus` opt-in because fused-off CUs can be defective). Unit-tested;
  **not yet run on silicon**.
- **Native gfx1013 ISA kernel pack** `00-engine/kernels/gfx1013/`: `k_swiglu`,
  `k_argmax_p1`, `k_argmax_p2` assemble and pass `make verify`.

- **SOC15 segment fix**: several registers (`RLC_*`, `GRBM_GFX_INDEX`, all
  `CP_*`) live in GC segment 1 (`0xa000`), not segment 0. Corrected in
  `amd_regs.inc`/`amd_cp.asm`. This was a real correctness bug.
- **Register BAR fix (2026-12-08)**: the MMIO window is **BAR5**, not BAR0
  (`amdgpu_device.c` maps `rmmio` from BAR5 for every asic >= Bonaire). BAR0 is
  the 256 MiB framebuffer aperture, so every register access in the bring-up was
  going into VRAM and being dropped. See `RESEARCH.md` "Register BAR".
- **Base-offset audit (2026-12-08)**: `CP_STAT` and the three `GCVM_*` registers
  used by GPUVM attach were missing the GC segment-0 base (`0x1260`).
  `tests/reg_offsets.py` now checks all 21 register defines against
  `gc_10_1_0_offset.h`: 0 mismatches.
- **PSP path (2026-12-08)**: `amd_psp.asm` (mailbox probe, GPCOM ring create,
  command submit with monotonic fence, `SETUP_TMR` / `LOAD_IP_FW` /
  `AUTOLOAD_RLC`) and `amd_lowmem.asm` (`EFI_ALLOCATE_MAX_ADDRESS` inside the
  firmware's 512 MiB GART aperture). On hardware: the PSP **processes our GPCOM
  commands** (fence written, `resp.status == 0`) once the ring is below the
  aperture; a ring at 6.4 GiB is accepted and silently ignored.
  See `bc250/PSP_PLAN.md`.
- **RLC order fix (2026-12-08)**: `rlc_start` now sets `RLC_PG_CNTL[23]` (no SMU
  handshake) first, `rlc_stop` is a read-modify-write, and `update_spm_vmid`
  (0xf) runs before start - matching the `AMDGPU_FW_LOAD_DIRECT` branch of
  `gfx_v10_0_rlc_resume`.
- **Firmware container** `amd_fw_pack.py` packs the 7 blobs into one `AMD_FW.BIN`
  and `amd_fw_container` looks them up; verified against the real blobs.
- **Firmware header parser** `amd_fw.asm` (`amd_fw_parse`), verified against all
  seven real BC-250 blobs via `baremetal/tests/amd_fw_parse_test.asm`
  (`pfp 0x94 / me 0x63 / ce 0x25 / mec 0x90 / rlc 0x0d / sdma 0x34`).
- **GPUVM range mapping** `amd_gpuvm_map_range`; bring-up stage 10b identity-maps
  the firmware blobs and MQD/ring/EOP/rptr before attaching the VMID.
- **Firmware staging in the loader** `amd_stage_firmware` (tolerant; absence does
  not abort boot) + `amd_build_ctx`; `gpu_probe` allocates the queue structures
  and calls `amd_gpu_bringup`, printing the stage code. `load_file` accepts a
  zero expected size so `AMD_FW.BIN` can be any length.
- **Kernel dispatch** `amd_kernel_dispatch`: places a 64-byte AQL packet at the
  ring write pointer and submits it; unit-tested (header/kernel_object/kernarg/
  completion/grid/wg fields, wptr advance).
- **Bring-up orchestration** `amd_bringup.asm`: `amd_gpu_bringup(ctx)` runs the
  12 stages (40CU → RLC → autoload → PFP/CE/MEC → CP enable → GPUVM → AQL) and
  returns a precise stage code. Walked successfully on a synthetic BAR0.
- **AQL compute queue** `amd_aql.asm`: `v10_compute_mqd` builder (KFD values,
  offsets from `v10_structs.h`), queue setup (`amd_hqd_load` + VMID invalidate),
  doorbell-less submit via `CP_HQD_PQ_WPTR_LO`. `driver_submit_compute` is real.
- **MEC/HQD AQL block load** `amd_hqd_load` (56-register HQD copy + doorbell +
  wptr poll), port of `kgd_hqd_load`, unit-tested.
- **CP enable + GPUVM attach** `amd_vm.asm`: `amd_cp_enable` (CP_ME_CNTL
  ME/PFP/CE halt bits + CP_STAT poll) and `amd_vm_attach/invalidate`
  (`GCVM_CONTEXT<n>_*`, engine-0 TLB invalidate). Unit-tested.
- **RLC pre-init** `amd_rlc.asm`: `amd_rlc_stop`, `amd_rlc_disable_cg_pg`,
  `amd_cp_set_max_context` (CP_MAX_CONTEXT / CP_DEVICE_ID). Unit-tested.
- **CP microcode loader** `amd_cp.asm` (`amd_cp_load_pfp/ce/mec1/mec2`), a port of
  `gfx_v10_0_cp_gfx_load_*_microcode`; its register sequence is unit-tested
  against a synthetic BAR0 (IC invalidate → poll → base → jump table → version).

- **Bootable AMD UEFI image** `make -C 00-engine/baremetal amd-efi TARGET=amd-gfx1013`
  → valid PE32+ `BOOTX64_AMD.EFI` (119,808 B). Runs `gpu_probe` + telemetry + the
  shared TUI. Payload staging is stubbed via `drivers/amd_gfx1013/amd_compat.inc`
  (`load_qwen35_payloads`, `radix3_build`, `fw_sections`, `shared_selftest`),
  and `build/manifest.inc`/`ga102_blobs.inc` are empty. Absolute-relocation
  warnings are the loader's own relocation records (demoted, not errors).

## Incomplete / not working

- **The queue is never fetched (Phase 4, M2 gate).** Everything up to and including
  the HQD load works on silicon: PSP GPCOM path, ten `LOAD_IP_FW` frames, RLC on
  loaded microcode, CP enable, GPUVM map + attach, `CP_HQD_ACTIVE=1` with our ring
  base. `CP_HQD_PQ_RPTR` stays 0, so no packet is consumed and **no GPU kernel has
  executed on BC-250 silicon.** Next: the wptr poller or a real doorbell
  (`reference/bringup-sequence.md` §8).
- **Full AMD `BOOTX64.EFI`** is not buildable: the loader's `build/manifest.inc`,
  `build/ga102_blobs.inc` and the ISO packer are NVIDIA-specific. Needs a
  target-generalised firmware/asset staging step (see `TODO.md`).
- **Kernel coverage:** only 3 of the required decode kernels exist; `gemv_q8_0`,
  `rmsnorm`, `embed`, `rope`, `attn`, `q4_k` are TODO.
- **CU unlock: mechanism known, dispatch unmeasured.** The board is fused to 24 CU
  (`CC=0xfff80000` cold) and stock amdgpu enumerates from that fuse, which is why
  KFD says 24 while the masks say 40. One anomaly is open: a Linux boot reads
  `CC=0xffe00000` although nothing in stock amdgpu writes it
  (`reference/linux-ground-truth/cu-masks.md`). Whether the extra 16 CUs execute is
  unmeasured — it needs one AQL kernel, i.e. it is behind the M2 gate.
- **`tui_hud.inc` temperature/P-state** still routes through NVIDIA RM paths;
  the AMD shims make it assemble but the HUD is not yet wired to
  `driver_query_telemetry`.

## Current working features

- `make TARGET=amd-gfx1013` builds the kernel pack. (No ARM64/EFI output.)
- `make -C kernels/gfx1013 verify` passes.
- `baremetal/tests/amd_driver_smoke.asm` passes.
- All upstream NVIDIA/CPU targets still build unchanged.

## Known bugs

- None open in the AMD driver logic (the two found by the smoke test — a
  `bitmask(n)` off-by-one and a child-table pointer clobber — are fixed).
- Started up: `amd_gpuvm_walk` reports `leaf_bytes` 4096 for all leaves (2 MiB
  blocks are deliberately not emitted yet).

## Build status

| artefact | command | result |
|---|---|---|
| gfx1013 kernel pack | `make -C 00-engine/kernels/gfx1013` | ✅ builds |
| kernel pack verify | `make -C 00-engine/kernels/gfx1013 verify` | ✅ PASS (3 kernels) |
| driver smoke test | see `README.md` | ✅ exit 0 |
| GUEST/`-f bin` compile | `nasm -f bin tests/amd_probe_binfmt.asm` | ✅ compiles |
| firmware parser | `./build/amd_fw_parse_test <blob>` (7 real blobs) | ✅ all valid |
| NVIDIA regression | `make TARGET=nvidia-ga10x linux verify-static` | ✅ builds + static-verifies (unchanged) |
| `make TARGET=amd-gfx1013` | `00-engine` | 🟡 kernel pack only |
| AMD `BOOTX64_AMD.EFI` | `make -C 00-engine/baremetal amd-efi TARGET=amd-gfx1013` | ✅ builds (PE32+, 119,808 B) |
| kernel image header | `make -C 00-engine/kernels/gfx1013 verify` | ✅ 'GFXK' header validated |
| firmware container | `amd_fw_container_test` (real blobs) | ✅ all 7 match |

## Test status

- Unit/functional: driver logic ✅ (host). ISA structure ✅ (disassembler).
- Hardware: **none**. No BC-250 silicon validation of this port yet.

## Hardware verification status

**Not verified.** The test board
(`ssh bc250@192.168.50.222`) has been used read-only for register/discovery
ground truth. No code from this port has run on it.

## Immediate next steps

1. Implement Phase 4 (`TODO.md` P0): PSP/RLC/MEC init + AQL queue in
   `drivers/amd_gfx1013/`, or path validations through `ROCm` *as a one-off test*.
2. Make the baremetal build target-general (manifest/blobs/ISO) so an AMD
   `BOOTX64.EXE` can be produced.
3. Settle the 24-vs-40 CU question on the board with a controlled test.
4. Add `k_gemv_q8_0` + `k_rmsnorm` and re-run the pack verifier.
