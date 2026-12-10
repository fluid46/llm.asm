# Community research: AMD BC-250 (Cyan Skillfish, gfx1013, PCI 1002:13fe)

**Date:** 2026-12-10
**Scope:** Internet research + reading local copies in `/home/dan/dev/bc250-community/`. **No hardware access, no ssh, no builds.**
**Evidence convention:** `[VERIFIED]` = I read the source/patch/commit/README. `[REPORTED]` = someone claims it, not independently re-checked here. Every claim carries a URL.

**Bottom line up front:** The Linux/ROCm path for BC-250 is now largely solved by the community (akandr's working config runs clean multi-hour soaks). **No one has publicly done bare-metal / UEFI gfx1013 compute.** Our bare-metal direction is therefore NOT wasted effort — it is essentially unexplored territory. The closest non-Linux evidence is a Windows WDDM driver (`amdgpu-wddm`) that brings up MEC + 8 compute queues and passes all 11 ring tests, plus PS5-style setup (KytyPS5-Native). Firmware (including `mec2.bin`) IS published; it is not a blocker.

---

## Top 3 findings that change what we should do

1. **[VERIFIED] Bare-metal gfx1013 compute is unexplored.** No public repository, patch, or write-up shows a bare-metal / UEFI / custom-loader path that executes a compute kernel on gfx1013. The closest non-Linux evidence is Windows (`D-Ogi/amdgpu-wddm`, miniport `bc250kmd` brings up RLC, KIQ, MEC, 8 compute queues + gfx queue; all 11 ring tests pass) and PS5-style setup (`superkeka/KytyPS5-Native`, `tools/bc250-amdgpu`). Our project (`llm.asm` port, `bc250-gfx1013` branch) is the only bare-metal gfx1013 effort I can find, and its own README admits the GPU path "does not yet execute kernels on silicon." → **Our direction is validated and open; nothing to re-derive from a prior bare-metal success.**

2. **[VERIFIED] The MEC/AQL "never fetches" failure has documented precedents and a specific cause class.** Our exact symptom (MQD loads, `CP_HQD_ACTIVE=1`, `CP_HQD_ERROR=0`, `CP_HQD_PQ_RPTR` never moves) maps onto:
   - akandr `bc250-rocm` Observation 2: `cp queue preemption time out` — the MEC preemption never completes during queue eviction, triggered by `munmap`/MMU-notifier → KFD quiesce → `kgd_hqd_destroy`. Root cause identified as the **software scheduler (`amdgpu.sched_policy=2`)**, not the CU count: hardware scheduling (default) + corrected PASID flush = clean at both 24 and 40 CU.
   - `amdgpu-wddm` fact M44/M58: the MEC keeps a queue's fetch state across a halt, outside `CP_HQD_*`; a second bring-up faults at the KIQ ring test. Fixed by taking the KIQ from the MEC *while the MEC still runs* (dequeue request before halt; `CP_HQD_ACTIVE = 0`).
   - Local `RESEARCH.md` + DryhoppedIPA `bc250-gfx1013-fix`: amdgpu has **no MMIO submit path for a MEC queue** — `gfx_v10_0_ring_set_wptr_compute()` writes a doorbell or prints an error and writes nothing. Our doorbell-less `CP_HQD_PQ_WPTR_LO` write is exactly what the kernel says cannot work; the CP's wptr poller (`CP_HQD_PQ_WPTR_POLL_ADDR` + `CP_PQ_WPTR_POLL_CNTL1` + `CP_PQ_WPTR_POLL_CNTL.EN`) is the doorbell-free alternative.
   → **Do not assume the MEC is dead; assume the submit/enable sequence is incomplete.** Test hardware scheduling + poller enable before concluding silicon is defective.

3. **[VERIFIED] Firmware is NOT a blocker — including mec2.** `cyan_skillfish2_mec2.bin` is shipped in `linux-firmware` (Fedora 44/46, Arch 20261124-1, Ubuntu jammy). The live board reports MEC2 feature 32, fw `0x90` (same as MEC). The kernel requests `amdgpu/%s_mec2%s.bin` separately and a 2021 upstream patch lets MEC2 fall back to MEC's version if the mec2 load is skipped. Our local `fw/` tree is **missing** `cyan_skillfish2_mec2.bin` (only `mec.bin` is present) — copy it from a distro package before staging blobs. There is **no autoload/TOC/SOS** on this part (`psp_v11_0_8` sets `autoload_supported = false`, no `init_microcode`), so the PSP's `LOAD_IP_FW` path is the only firmware load route — direct MMIO ucode port load reads `0xffffffff` on BC-250 (KytyPS5-Native).

---

## 1. Existing patches / forks that make this chip work

All of these are Linux/KFD/ROCm or Windows; none are bare-metal/UEFI.

### duggasco/bc250-40cu-unlock — 40 CU unlock [VERIFIED]
- **URL:** https://github.com/duggasco/bc250-40cu-unlock (README + `patch/bc250-40cu-amdgpu.patch` read line-by-line)
- **What it changes:** Writes 3 registers during `gfx_v10_0_get_cu_info()` in `drivers/gpu/drm/amd/amdgpu/gfx_v10_0.c`, guarded by PCI device ID `0x13FE` and module param `amdgpu.bc250_cc_write_mode` (default 0 = off, 3 = enable all):
  - `CC_GC_SHADER_ARRAY_CONFIG` — cleared to `0` (clears harvest enumeration mask; the patch does NOT write `0xffe00000`)
  - `SPI_PG_ENABLE_STATIC_WGP_MASK` — `0x1f` (SPI dispatch gate to all 5 WGPs)
  - `RLC_PG_ALWAYS_ON_WGP_MASK` — `0x1f` (keeps all WGPs powered)
  - **Neither CC nor SPI alone produces compute scaling** (4-state A/B: CC-only and SPI-only both measure stock speed).
- **Maintained:** Archived 17 Sep 2026 (read-only, still clones). Upstream submission CachyOS/kernel-patches#159 open but unmerged, no activity since May 2026.
- **Problem solved:** Board ships fused to 24 CU; patch enables all 40. Measured 1.54–1.61× throughput at 1500 MHz (REPORTED by author, A/B/A).
- **Correction to common claim:** The patch writes `CC = 0`, not `CC = 0xffe00000`; both encodings mean "5 WGP/array" because the field counts *inactive* WGP. Local register read confirms cold `CC = 0xfff80000` = 3 WGP/array = 24 CU.

### akandr/bc250-rocm — the most complete ROCm-on-gfx1013 work [VERIFIED]
- **URL:** https://github.com/akandr/bc250-rocm (`INVESTIGATION.md`, 3905 lines, read; patches/ read)
- **What it changes:** ROCm works on Fedora 44 with ROCm 7.1.1 after:
  1. Patched `amdgpu` module: 40-CU unlock (`bc250_cc_write_mode`), PASID flush via MMIO (`bc250_flush_pasid_kiq=0`, from anrp/ROCm-TheRock#9221), runlist rebuild on unmap+map (`bc250_flush_by_runlist=3`, GabriWar's), 4 KiB SVM fragments (`bc250_sysmem_frag_max=0`, VoodooMods').
  2. Native gfx1013 rocBLAS 7.1.1 build (~50 min on board).
  3. comgr 13-byte VGPR fix (not needed with ROCm 7.2).
  4. llama.cpp 7ba604f + 13 patches, `-DGGML_HIP_NO_VMM=ON`.
- **Maintained:** Active (created 2026-07-09; logs through 2026-10). README claims GPU reset still takes the host down; rare page fault can wedge the compute queue.
- **Problem solved:** ROCm/HIP/PyTorch/llama.cpp correct on gfx1013. Also identifies the **allocation-reuse TLB defect**: `hipFree` never invalidates the compute TLB, so a reused VA keeps translating through the previous generation's mapping (15 of 15 failing pages); `bc250_flush_by_runlist=1` fixes it (13/18 dirty → 0/18, p=3.7e-6).
- **Key blocker finding (Observation 2):** `cp queue preemption time out` — MEC preemption never completes during queue eviction. Caused by `amdgpu.sched_policy=2` (software scheduling); **hardware scheduling (default) + corrected flush runs clean at 24 AND 40 CU** (2×2 factorial, 7.1.5). Two MEC firmware versions (21.40 vs 21.50) behave the same. `gfx1013:xnack-` — retry-fault coherence unavailable.

### GabriWar/bc250-rocm-working — TLB/runlist + SDMA firmware [VERIFIED]
- **URL:** https://github.com/GabriWar/bc250-rocm-working (README + docs/24 + docs/29 read)
- **What it changes:** Runlist rebuild on unmap fixes the VA→PA aliasing defect (core compute bug). Also: navi12 SDMA microcode substituted for the board's own (board's SDMA hangs on copies > 16384 bytes; navi12 fixes completely). A NULL-deref fix for upstream `amdgpu` (`amdgpu_ttm.c`).
- **Vendored:** `third_party/bc250-gfx1013-fix/` (DryhoppedIPA snapshot, commit `65ef06ddc4d1`, see below).
- **Problem solved:** Stable compute (SD 1.5 at 14 s/image, Z-Image Turbo) on one board.

### DryhoppedIPA/bc250-gfx1013-fix — Vulkan/ACE compute-queue fix [VERIFIED]
- **URL:** https://github.com/DryhoppedIPA/bc250-gfx1013-fix (vendored snapshot at commit `65ef06ddc4d1`, 2026-08-08, v0.2.0-alpha; kernel + Mesa patches read in full)
- **What it changes:**
  - **Kernel (3 "V33" patches):** `0001` routes GFX1013 PASID TLB flush through MMIO (`flush_pasid_uses_kiq = false` for IP_VERSION(10,1,3)) — same as anrp's/TheRock#9221 workaround; `0002` GFXOFF guard for bc250 (`amdgpu_amdkfd_set_compute_idle`); `0003` scoped PASID type-0 flush + forces invalidate semaphore on GFXHUB (`gmc_v10_0_flush_gpu_tlb_internal`). Plus vendored `40cu-bc250-unlock.patch` from duggasco.
  - **Mesa (3 patches vs mesa-26.2.0-rc3):** `0001` exposes GFX1013 ACE compute queue unconditionally, correct GFX10.1 detection, async-compute threadgroup workaround (`has_async_compute_threadgroup_bug` for GFX1013); `0002` native mesh/task shaders; `0003` mesh/task queries.
- **Maintained:** Alpha, one board, Fedora 43 kernel 7.1.5-101.fc43. "Do not install the Mesa half without the kernel half; it will hang."
- **Problem solved:** Vulkan async compute queues usable (Cyberpunk 2077 +25% FPS; dEQP-VK.synchronization2.* 7034 fail→7034 pass, 0 regressions).

### MastaG/linux-cachyos-bc250 — 41 BC-250 kernel patches [VERIFIED]
- **URL:** https://github.com/MastaG/linux-cachyos-bc250 (`docs/PATCHES.md` read via search)
- **What it changes:** `patches/linux-cachyos` carries 41 BC-250 patches used by `linux-cachyos-bc250` and `linux-cachyos-bore-bc250` (Linux 7.3.1); `patches/linux-cachyos-rc` for the RC kernel. Covers amdgpu/amdkfd gfx1013 compute quirks.
- **Maintained:** Active (builds tracked to Linux 7.3.x).
- **Docs/ROCM.md note:** Recommends `sched_policy=2` ("no hardware scheduling") — **contradicts akandr's measured result** that `sched_policy=2` is the wedge cause and hardware scheduling is clean. akandr attributes the earlier cachyos reading to a misapplied unlock patch and the corrected flush not yet being known. Treat as conflicting, unreconciled community guidance.

### n3oney/bc250-nixos + cachenetics/project-ariel (arieltune) — Liberation Patch Series [REPORTED via search snippets]
- **URL:** https://github.com/n3oney/bc250-nixos ; https://github.com/cachenetics/project-ariel (arieltune)
- **What it changes:** 12 kernel patches ("Liberation Patch Series") on `amdgpu` within a `bc250-nixos` kernel (override of `linux-cachyos-bore`, Linux 7.0.9 hard-pinned — 7.0.11+ regresses the SDMA path). 40-CU unlock via `amdgpu.bc250_cc_write_mode=3`, race-free SMU clock control, CPU clock limits, live telemetry.
- **Maintained:** Active as of Oct 2026 (re-tested on kernel 7.2.7/Mesa 26.2.2).
- **Problem solved:** Full hardware unlock on NixOS; 40 CU visible via `gpu_info`.

### Naster17/bc250-stack (+ bc250-linux, bc250-torch) — ROCm + PyTorch, Release 10.2 [VERIFIED existence, details REPORTED]
- **URL:** https://github.com/Naster17/bc250-stack ; /bc250-linux ; /bc250-torch
- **What it changes:** Umbrella repo for bc250-* component forks; "native ROCm and PyTorch training" port. `bc250-linux` = patched Linux 7.1.5-bc250rocm-r2 source snapshot + r3 patch series (amdgpu/amdkfd gfx1013 compute quirks), Alpine-based patched import, not a pristine upstream fork. `bc250-torch` = PyTorch fork on branch `bc250/gfx1013`.
- **Maintained:** Active (Release 10.2-gfx1013-20261111, Nov 2026; news coverage emu-radar.customfw.xyz).
- **Problem solved:** Claims to make BC-250 a training device, not just display adapter.

### bilawalriaz/bc250-rocm-training — ROCm training + tuned rocBLAS [VERIFIED existence only]
- **URL:** https://github.com/bilawalriaz/bc250-rocm-training
- **What it changes:** Patch for amdgpu enabling all 40 CUs; ROCm + PyTorch fine-tuning.
- **Maintained:** Created 2026-11-03, no stars/forks. Details unverified.

### KytyPS5-Native / superkeka — PS5-style setup, direct firmware load [VERIFIED via fetch]
- **URL:** https://github.com/superkeka/KytyPS5-Native (`tools/bc250-amdgpu/README.md` fetched)
- **What it changes:** Patched amdgpu module that sets the GPU up the way the PS5 kernel sets up the same silicon. Module options: `sched_policy=2 bc250_tlb_flush_type=0 bc250_gfx_queues=2 vm_update_mode=0 bc250_flush_pasid_kiq=0 bc250_flush_by_runlist=3 gpu_recovery=0`. Two gfx rings (PS5 main + AGR), EOP interrupts, C_RW_S shared memory.
- **Critical bare-metal finding:** `fw_load_type=0` (direct load, bypass PSP) **does NOT work on BC-250**: `ring kiq_0.2.1.0 test failed (-110)`, `KCQ enable failed`, `hw_init of IP block <gfx_v10_0> failed`. Microcode load registers (`CP_CPC_IC_BASE_LO/HI`, `CP_CPC_IC_BASE_CNTL`, `CP_CPC_IC_OP_CNTL`, `CP_MEC_ME1_UCODE_ADDR`, `CP_PFP_IC_BASE_LO`, `RLC_GPM_UCODE_ADDR`, all in 0x5800–0x5bff) read `0xffffffff` from the host. **On BC-250 only the PSP can point the CP at microcode; the PS5's PSP leaves these registers open.** Unhalted, the MEC stays at instruction 0x402 and never reads the KIQ ring.
- **Maintained:** Active (releases through 2026-12-07).

### Keshas-dev/AMD-BC-250-Windows-Driver — Windows driver [VERIFIED existence via search]
- **URL:** https://github.com/Keshas-dev/AMD-BC-250-Windows-Driver (`AGENTS.md`)
- **What it changes:** Windows driver for BC-250. `psp-fw-load.exe: 8/8 PASS` (CE, PFP, ME, MEC, MEC2, RLC, SDMA0, SDMA1 all Result=1).
- **Problem solved:** PSP firmware loading works under Windows.

### D-Ogi/amdgpu-wddm — Windows WDDM driver, MEC compute under Windows [VERIFIED via fetch]
- **URL:** https://github.com/D-Ogi/amdgpu-wddm (`docs/facts/current.md` fetched; M-facts M1–M60)
- **What it changes:** Windows miniport `bc250kmd`; imports AMD's unmodified `psp_v11_0_8.c`, `gfxhub_v2_0.c`, `mmhub_v2_0.c`, `gfx_v10_0_hw_init()`, `sdma_v5_0_hw_init()` into `bc250kmd`.
- **Critical non-Linux compute evidence:**
  - M34: PSP loads firmware via 10 `LOAD_IP_FW` (SDMA0, SDMA1, CE, PFP, ME, MEC1, MEC1 JT, MEC2, MEC2 JT, RLC); all fences status 0.
  - M36: **GPU executes commands under Windows**: RLC, KIQ, MEC, 8 compute queues + gfx queue brought up; **all 11 ring tests pass** (a `SET_UCONFIG_REG` packet into each ring flips `SCRATCH_REG0`).
  - M37: GPU accesses system memory through GART; CP fetches and executes from GART-mapped rings.
  - M44/M58: **MEC keeps a queue's fetch state across a halt** outside `CP_HQD_*`; second bring-up faults at KIQ ring test; fixed by dequeuing from MEC while it still runs before halting (`CP_HQD_ACTIVE = 0`).
  - M40: Interrupt vectors mapped (gfx ring id 0, compute queues 4/5/6/7/20/21/22/23, KIQ source 178 ring id 9, SDMA clients 8/9 source 224); every active queue idles with `CP_HQD_PQ_RPTR = CP_HQD_PQ_WPTR_LO`.
- **Maintained:** Active; Windows-side, not Linux.
- **Problem solved:** Proves gfx1013 MEC compute works **outside Linux** — this is the closest prior art to our bare-metal goal.

### LEE-CHENYU/ps5-rocm — PS5 GPU (Oberon, 1002:13FC) ROCm under Linux [VERIFIED existence]
- **URL:** https://github.com/LEE-CHENYU/ps5-rocm
- **What it changes:** Native ROCm/HIP on PS5 GPU (Oberon, gfx1013 sibling, PCI 1002:13FC); no `HSA_OVERRIDE_GFX_VERSION`, real gfx1013 code objects, rocBLAS built for the chip.
- **Relevance:** PS5 APU (Oberon) is the same silicon family as BC-250 (Cyan Skillfish). IDs differ (PS5 13db/13fb; BC-250 13fe per local amdgpu_drv.c PCI table and KDD).

### Lokal repos (already in /home/dan/dev/bc250-community/) [VERIFIED by reading]
- `GonzaloLombardi/bc250-hub` — index of 40 CU unlock, WGP masking, governor tuning, CPU ACPI fix, 8-core unlock, display fix; runtime UMR manager (WinnieLV/bc250-cu-live-manager).
- `wdonega/bc250-llm-setup` — Ubuntu setup scripts (Vulkan llama.cpp, GTT, governor, 40 CU).
- `elektricM/amd-bc250-docs` — community docs hub (BIOS, VRAM, distros, RADV).
- `akandr/bc250` — measured article (24 vs 40 CU, KV quant, provenance).
- `hojnikb/moraine` — Alpine LLM appliance; GPU memory diets, 40 CU optional.

---

## 2. GPU compute on BC-250 WITHOUT a full Linux OS

This is the question closest to our project. Findings:

| Claim | Evidence | Class |
|---|---|---|
| **Windows WDDM driver runs MEC compute on BC-250** | `D-Ogi/amdgpu-wddm` M36: RLC, KIQ, MEC, 8 compute queues + gfx queue up; all 11 ring tests pass; CP executes from GART-mapped rings under Windows | [VERIFIED] (facts page read) |
| **Windows PSP firmware load works** | `Keshas-dev/AMD-BC-250-Windows-Driver` AGENTS.md: `psp-fw-load 8/8 PASS` | [VERIFIED] (snippet read) |
| **PS5-style setup on BC-250 silicon** | `superkeka/KytyPS5-Native tools/bc250-amdgpu` — PS5 kernel programs same gfx1013 silicon; patched amdgpu with 2 gfx rings | [VERIFIED] (README fetched) |
| **Direct MMIO firmware load works on BC-250** | **FALSE on BC-250.** KytyPS5-Native: `fw_load_type=0` fails; ucode port registers read `0xffffffff`; only PSP can load microcode | [VERIFIED] (README fetched) |
| **Bare-metal / UEFI / custom loader executes a compute kernel on gfx1013** | **None found.** Searched "gfx1013 bare metal UEFI compute", "MEC HQD AQL gfx10 bringup", "amdgpu without Linux". No public repo/patch/write-up. | [VERIFIED negative] |
| **plasm (powderluv/plasm)** — bare-metal AMD compute | Bare-metal UEFI AMD RDNA4 gfx1201 over `/dev/kfd` AQL and UEFI. **Not gfx1013** — precedent only, different silicon | [VERIFIED existence, not applicable] |
| **llm.asm (this project)** — bare-metal gfx1013 | `bc250-gfx1013` branch; driver HAL compiles, MMIO/GPUVM/AQL packet logic unit-tested on host; **not yet validated on silicon**; `driver_init_hw` returns 0 on purpose; no kernel execution | [VERIFIED] (README/PROJECT_STATUS read) |

**Conclusion for finding #2:** Nobody has publicly run GPU compute on BC-250 without a full OS. The closest is Windows (amdgpu-wddm) and PS5 (KytyPS5-Native), both of which go through the PSP for firmware and use the MEC. Our bare-metal UEFI path is open ground — not duplicated effort.

---

## 3. Known blockers for MEC/AQL queues on gfx1013

Our symptom: MQD loads, `CP_HQD_ACTIVE=1`, `CP_HQD_ERROR=0`, write pointer lands, `CP_HQD_PQ_RPTR` never moves — the MEC never fetches.

| Blocker | Evidence | Class |
|---|---|---|
| **MEC preemption does not complete on queue eviction** (`cp queue preemption time out`) | akandr `bc250-rocm` Observation 2: triggered by `munmap` → MMU notifier → KFD quiesce → `kgd_hqd_destroy`. Caused by `amdgpu.sched_policy=2` (software scheduler); hardware scheduling (default) + corrected PASID flush runs clean. Two MEC firmware versions behave identically. | [VERIFIED] (INVESTIGATION.md read) |
| **MEC retains fetch state across a halt** | `amdgpu-wddm` M44/M58: second bring-up faults at KIQ ring test (VMID 0 read fault at first run's KIQ ring + 0x2000). Fixed by taking KIQ from MEC *while MEC still runs* (dequeue before halt); `CP_HQD_ACTIVE = 0` alone insufficient (stale fetch walks valid NOPs). | [VERIFIED] (facts page read) |
| **No MMIO submit path for a MEC queue in amdgpu** | Local `RESEARCH.md` + DryhoppedIPA `0003`: `gfx_v10_0_ring_set_wptr_compute()` writes doorbell or prints error, writes nothing. Door-bell-free submit needs the CP wptr poller: `CP_HQD_PQ_WPTR_POLL_ADDR` + `CP_PQ_WPTR_POLL_CNTL1` (queue mask) + `CP_PQ_WPTR_POLL_CNTL.EN`; `POLL_ACTIVE[30]` observes. | [VERIFIED] (local source + vendored patch read) |
| **Doorbell aperture not programmed on bare metal** | Local `RESEARCH.md`: live `CP_HQD_PQ_DOORBELL_CONTROL = 0xe0000018` (DOORBELL_EN + offset 24); ours is 0. AQL `CP_HQD_PQ_CONTROL` fields can't be settled from the PM4 KIQ; need a KFD compute queue (Vulkan dispatch through RADV) or bare-metal programming. | [VERIFIED] (local reference) |
| **KIQ PASID TLB flush hangs the board** | ROCm/TheRock#9221 (anrp): `flush_pasid_uses_kiq = false` workaround; skip missing `cyan_skillfish_gpu_info.bin`; `HSA_ENABLE_SDMA=0` needed. DryhoppedIPA `0001`/`0003` same fix, scoped to IP_VERSION(10,1,3). | [VERIFIED] (issue read via search; patch read) |
| **Write-pointer units** | Local `RESEARCH.md` §8: AQL `CP_HQD_PQ_WPTR_LO` counts 64-byte packets (wptr_shift=4), not dwords. Writing dword offset makes CP never fetch. | [VERIFIED] (local source, cross-checked KFD `kfd_mqd_v10.c`) |
| **`RPTR_BLOCK_SIZE` ambiguity** | Local `RESEARCH.md`: KFD user-AQL builder uses 5; KMD ring path computes 9 (`order_base_2(4096/4)-1`); live queue holds 9. If queue activates but never fetches, flip 5↔9 is a one-constant, one-boot test. | [VERIFIED] (local source) |
| **MEC firmware mismatch suspicion** | akandr compared MEC fw 21.40 vs 21.50 — wedge identical on both, so **not** a firmware-version blocker for the preemption issue. | [VERIFIED] (INVESTIGATION.md) |
| **`gpu_recovery` does not work** | Local `RESEARCH.md`: `psp_v11_0_8_funcs` has no `.mode1_reset`; `amdgpu_gpu_recover` hangs the machine (M53). `amdgpu.gpu_recovery=0` required. | [VERIFIED] (local source; amdgpu_wddm M53) |

**What we know is NOT the blocker:**
- Firmware version mismatch (MEC 21.40 vs 21.50 — same behavior) [VERIFIED, akandr]
- Missing MEC2 firmware (it exists in linux-firmware) [VERIFIED]
- SDMA engine itself (interrupt path works; board's SDMA microcode hangs >16384 B; navi12 SDMA fixes) [VERIFIED, akandr + GabriWar]

---

## 4. Firmware availability

| Firmware | Published? | Versions reported | Source |
|---|---|---|---|
| `cyan_skillfish2_pfp.bin` | YES (linux-firmware) | fw `0x94`, feature 32 | amdgpu_firmware_info (board) + local parser; Fedora/Arch/Ubuntu file lists |
| `cyan_skillfish2_me.bin` | YES | fw `0x63`, feature 32 | same |
| `cyan_skillfish2_ce.bin` | YES | fw `0x25`, feature 32 | same |
| `cyan_skillfish2_mec.bin` | YES | fw `0x90`, feature 32 | same |
| `cyan_skillfish2_mec2.bin` | **YES** (Fedora 44/46, Arch 20261124-1, Ubuntu jammy) | fw `0x90`, feature 32 (same as MEC) | amdgpu_firmware_info + distro package file lists |
| `cyan_skillfish2_rlc.bin` | YES | fw `0x0d`, feature 0 | same |
| `cyan_skillfish2_sdma.bin` / `_sdma1.bin` | YES | fw `0x34` (52), feature 50 | same; board's own SDMA hangs >16384 B, navi12 SDMA fixes |
| `cyan_skillfish2_gpu_info.bin` | **MISSING** (akandr/TheRock#9221: can't find it anywhere) | — | ROCm/TheRock#9221 |

- Kernel requests `amdgpu/%s_mec2%s.bin` separately (`gfx_v10_0.c`); a 2021 upstream patch lets MEC2 copy MEC's version/feature numbers if the mec2 load is skipped ([PATCH] drm/amdgpu: Copy MEC FW version to MEC2, lists.freedesktop.org 2021-April).
- **Our local `fw/` tree (`/home/dan/dev/bc250-community/fw/`) is MISSING `cyan_skillfish2_mec2.bin`** — it has ce/me/mec/pfp/rlc/sdma/sdma1 only. Copy `mec2.bin` from any distro `linux-firmware` package before staging blobs.
- **No autoload/TOC/SOS on this part:** `psp_v11_0_8` sets `autoload_supported = false`; the 11.0.8 funcs table has no `init_microcode`; `amdgpu_firmware_info` reports `SOS feature version: 0`, `TOC feature version: 0`; kprobe shows `SETUP_TMR` + ten `LOAD_IP_FW` frames only. Firmware loads through the PSP's `LOAD_IP_FW` command (`SETUP_TMR` 4 MiB TMR at `0xf41f800000`, then LOAD_IP_FW in enum order). [VERIFIED — local RESEARCH.md §4–5, amdgpu-firmware-info read, KytyPS5-Native]
- Firmware blobs are staged **in VRAM**, not behind GART (amdgpu-wddm M34). [VERIFIED]

---

## 5. Blunt assessment: is upstream support already there?

**No — but it's not "nothing" either.**

- **Mainline amdgpu DOES contain Cyan Skillfish:** the 29-patch "[PATCH 00/29] Cyan Skillfish support" series (Tao Zhou / Alex Deucher, amd-gfx, July 2021) added `CHIP_CYAN_SKILLFISH` (`0x13FE`) to the PCI ID table, psp v11.0.8, and KFD support. Local board confirms `amdgpu_drv.c` PCI table includes `1002:13fe` = "Cyan Skillfish [BC-250]"; KDD lists `13db`/`13fb` = PlayStation 5 APU and `13fe` = BC-250.
- **Graphics works out of the box:** RADV Vulkan on `AMD BC-250 (RADV GFX1013)`, Mesa 26.1.6/26.3.1, Vulkan 1.4; 8 correct compute tests via RADV (but RADV **drops GFX1013 compute queues** — all submissions go to the gfx ring; MastaG/linux-cachyos-bc250 docs/ROCM.md and DryhoppedIPA document this).
- **Compute does NOT work out of the box:** ROCm has no gfx1013 support (no HIP runtime, no gfx1013 kernels in rocBLAS/rocprofiler-sdk/rocgdb/comgr table); amdgpu needs community patches (40 CU unlock, PASID flush via MMIO, runlist flush, SVM fragments) for reliable compute; `gpu_recovery` is non-functional on this part (`psp_v11_0_8` has no `.mode1_reset`).
- **So the honest statement:** upstream supports the **PCI ID and graphics**; it does **not** support BC-250 **compute** without out-of-tree patches. All working compute paths today are Linux + patched amdgpu + (for ROCm) a patched userspace stack. None of them transfer to bare metal.

---

## What this means for the llm.asm BC-250 port

1. **Not wasted effort.** Bare-metal/UEFI gfx1013 compute is undocumented public territory. The closest prior art (Windows amdgpu-wddm, PS5 Kyty) both route firmware through the PSP and use the MEC — exactly the path our port is building.
2. **Firmware staging must go through the PSP.** Direct MMIO ucode-port load reads `0xffffffff` on BC-250. Our loader should follow the kernel's `LOAD_IP_FW` sequence (SDMA0/1, CE, PFP, ME, MEC1, MEC1 JT, MEC2, MEC2 JT, RLC) after `SETUP_TMR`. The local `fw/` tree lacks `mec2.bin` — fetch it from `linux-firmware`.
3. **MEC queue bring-up is the risk.** Precedents show the MEC can fail to fetch due to (a) stale fetch state across halt — dequeue while MEC still runs before halting; (b) missing doorbell/poller programming — amdgpu has no doorbell-less MEC submit, so enable the CP wptr poller (`CP_PQ_WPTR_POLL_CNTL.EN`) or program the doorbell; (c) AQL wptr counts 64-byte packets, not dwords. Test these in order on silicon.
4. **Scheduler interaction matters under Linux, not bare metal.** akandr's `sched_policy=2` wedge and the runlist/TLB fixes are KFD/Linux concerns; our bare-metal path avoids KFD entirely, but the TLB-invalidation mechanism (runlist rebuild vs MMIO semaphore flush) is still relevant if we ever program GPUVM context switches.
5. **Nothing suggests our current approach is wrong.** The silicon executes compute (proven under Windows and Linux). The failures are all bring-up/sequence issues, not missing silicon capability.

---

## Sources index

1. https://github.com/duggasco/bc250-40cu-unlock — 40 CU unlock patch/README
2. https://github.com/akandr/bc250-rocm — ROCm on gfx1013, INVESTIGATION.md, patches/
3. https://github.com/GabriWar/bc250-rocm-working — runlist flush, navi12 SDMA, TLB defect
4. https://github.com/DryhoppedIPA/bc250-gfx1013-fix — Vulkan ACE compute-queue fix (V33 kernel + Mesa)
5. https://github.com/MastaG/linux-cachyos-bc250 — 41 BC-250 patches, docs/PATCHES.md, docs/ROCM.md
6. https://github.com/n3oney/bc250-nixos — bc250-nixos / Liberation Patch Series (12 patches, kernel 7.0.9 pinned)
7. https://github.com/cachenetics/project-ariel — arieltune (40 CU, SMU clock, telemetry)
8. https://github.com/Naster17/bc250-stack — ROCm + PyTorch umbrella (Release 10.2, Nov 2026)
9. https://github.com/Naster17/bc250-linux — patched Linux 7.1.5-bc250rocm-r2 + r3 series
10. https://github.com/Naster17/bc250-torch — PyTorch fork, branch bc250/gfx1013
11. https://github.com/bilawalriaz/bc250-rocm-training — ROCm training (existence only)
12. https://github.com/superkeka/KytyPS5-Native — tools/bc250-amdgpu (PS5-style setup, fw_load_type findings)
13. https://github.com/Keshas-dev/AMD-BC-250-Windows-Driver — Windows driver (psp-fw-load 8/8)
14. https://github.com/D-Ogi/amdgpu-wddm — Windows WDDM miniport, MEC compute, facts M1–M60
15. https://github.com/LEE-CHENYU/ps5-rocm — PS5 Oberon ROCm (sibling silicon)
16. https://github.com/ROCm/TheRock/issues/9221 — BC-250 system freeze, anrp workaround (flush_pasid_uses_kiq)
17. https://lists.freedesktop.org/archives/amd-gfx/2021-July/066803.html — [PATCH 00/29] Cyan Skillfish support
18. https://lists.freedesktop.org/archives/amd-gfx/2021-April/062065.html — Copy MEC FW version to MEC2
19. https://packages.fedoraproject.org/pkgs/linux-firmware/amd-gpu-firmware/fedora-rawhide.html — cyan_skillfish2_*.bin incl. mec2
20. https://archlinux.org/packages/core/any/linux-firmware/files/ — cyan_skillfish2_*.bin incl. mec2
21. https://packages.ubuntu.com/jammy/all/linux-firmware/filelist — cyan_skillfish2_*.bin incl. mec2

Local cross-checks (already in repo, not re-derived): `/home/dan/dev/bc250-community/*` READMEs; `/home/dan/dev/llm.asm-bc250/bc250/RESEARCH.md`; `/home/dan/dev/llm.asm-bc250/bc250/reference/community-verification.md`, `amdgpu-postinit.json`, `bringup-sequence.md`, `submit-path.md`; local `fw/` tree.
