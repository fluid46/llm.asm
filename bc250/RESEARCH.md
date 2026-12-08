# RESEARCH — AMD BC-250 (gfx1013) community knowledge

Everything here is either **(V) verified by us** on the live test board / upstream
source, or **(R)** reported by the community and **not** independently verified by
this project. Do not treat (R) facts as ground truth without re-checking.

## 0. Test board facts (V — read-only, `ssh bc250@192.168.50.222`)

| item | value |
|---|---|
| OS / kernel | CachyOS, `7.3.6-3.453-cachyos-bc250` (custom, has `bc250_*` module params) |
| CPU | 8 cores / 16 threads visible (Zen2), governor `schedutil`, 800–3200 MHz |
| GPU | `1002:13fe` Cyan Skillfish, driver `amdgpu`, **GC 10.1.3**, BAR0 512 KiB @ `0xFE800000` |
| Memory | 15 566 640 kB total; **VRAM 512 MiB**, **GTT ~7600 MiB**; zram/zswap on |
| Discovery | `umr -ddt`: GC base `0x1260`, THM `0x16600`, HDP `0xf20`, MMHUB `0x1a000`, SMUIO `0x16800`, SDMA0/1 `0x1260` |
| CU registers | `CC_GC_SHADER_ARRAY_CONFIG = 0xffe00000`, `SPI_PG_ENABLE_STATIC_WGP_MASK = 0x1f`, `RLC_PG_ALWAYS_ON_WGP_MASK = 0x1f` |
| KFD | node 1: `simd_count 48`, `cu_per_simd_array 10`, `simd_per_cu 2`, `device_id 5118` |
| Patched module params | `bc250_cc_write_mode=0`, `bc250_flush_by_runlist=0`, `bc250_gfx_queues=1`, … |
| Telemetry | Tctl 45.6 °C, edge 39 °C, `pp_dpm_sclk` = 1500 MHz (states 350/1500/2230) |
| Firmware | `cyan_skillfish2_{ce,me,mec,mec2→mec,pfp,rlc,sdma,sdma1}.bin(.zst)`; PSP TMR 4 MiB @ `0xf41f800000` |
| ROCm | **not installed** (`rocminfo`/`hipcc`/`rocm-smi` absent); `opencl-mesa` present |
| Vulkan | RADV `AMD BC-250 (RADV GFX1013)`, Mesa 26.3.1, subgroupSize 64, 64 KiB LDS |

**(V) CU-unlock ambiguity (open question).** Register state is fully unlocked
(`SPI=0x1f`, `RLC=0x1f`, `CC=0xffe00000`), and `0x226f` matches the community's CC
offset. Yet KFD reports `simd_count 48` → 24 CU. Per the duggasco A/B/A test,
"enum 24 / dispatch 40" is the *no-speedup* state. Hypothesis: the running module
has `bc250_cc_write_mode=0`, so the driver does not republish the CC value into
its enumeration and `max_cu_per_sh` stays at the harvested 6. **Resolving this on
silicon is a P0 experiment** (`TODO.md`); do not assume 40 CU until measured.

## 1. Evidence table

| # | Discovery | Author / project | Implementation | Requirements | Limitations | Verified | Reusable by LLM.ASM |
|---|---|---|---|---|---|---|---|
| 1 | 40 CU needs **two** registers, not one | duggasco (`bc250-40cu-unlock`) | `CC_GC_SHADER_ARRAY_CONFIG` (enumeration) **+** `SPI_PG_ENABLE_STATIC_WGP_MASK=0x1f` (dispatch gate) **+** `RLC_PG_ALWAYS_ON_WGP_MASK=0x1f`; kernel patch with `bc250_cc_write_mode` | patched `amdgpu`, reboot | needs UMR post-boot for SPI if driver does not set it; 1.61× at 1500 MHz (R) | (R) A/B/A by author; register offsets (V) by us | **Yes** — encode both registers in the bare-metal GPU init |
| 2 | CC offset | duggasco | "GC offset 0x0226f" | — | — | (V by us) `0x1260+0x100f=0x226f` | Yes — `amd_regs.inc` |
| 3 | Enumerated-count formula | Linux `gfx_v10_0.c` | `wgp_active = ~( ~bitmask(max_cu_per_sh>>1) \| (CC>>16) \| (USER>>16) )` | — | capped by `max_cu_per_sh` | (V) upstream source | Yes — implemented in `amd_mmio.asm` |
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
(booted by platform firmware; 4 MiB TMR reserved). The bare-metal path must either
use the PSP bootloader interface or the RLC autoload path (see upstream
`gfx_v10_0.c`: `gfx_v10_0_rlc_backdoor_autoload_*`, `gfx_v10_0_cp_gfx_*`).

## 5. Unresolved questions

1. **Is the test board actually dispatching 40 CU?** (KFD says 24.) Needs a
   measured test, e.g. a scaling sweep at 24 vs 40.
2. Do we need `bc250_cc_write_mode=3` for enumeration, or can the bare-metal
   driver set both registers directly (we believe yes — see evidence #1/#3)?
3. Which init path is shortest from UEFI: PSP bootloader vs RLC autoload?
4. Is SDMA usable at all on this board without the navi12 microcode?
5. Exact GTT aperture the loader should expose to the GGUF streamer.
