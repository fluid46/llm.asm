# Porting `llm.asm` to the AMD BC-250 (`gfx1013`)

This is the target-specific guide for the AMD Cyan Skillfish / BC-250 port. It
follows the four-step shape of [`PORTING_GPU.md`](PORTING_GPU.md) and is **not**
a replacement for it. The goal is bare-metal: UEFI boot, native GPU init, no
Linux / ROCm / Vulkan at runtime.

## Target summary

| | |
|---|---|
| GPU | Cyan Skillfish, GC **10.1.3**, `gfx1013`, RDNA1-class, wave64, **no matrix cores** |
| PCI | `1002:13fe` |
| CPU | 8 × Zen2 (unlockable from 6) |
| Memory | 16 GB shared GDDR6; OS sees 512 MiB VRAM + ~7.6 GiB GTT — **weights live in GTT** |
| Firmware | `cyan_skillfish2_{pfp,me,ce,mec,mec2,rlc,sdma,sdma1}.bin`; PSP `11.0.8` already booted |

## Step 1 — Target manifest

`targets/amd-gfx1013.mk`:

```make
TARGET_NAME    := amd-gfx1013
GPU_VENDOR     := amd
GPU_ISA        := gfx1013
GPU_KERNEL_DIR := gfx1013
GPU_DRIVER     := amd_gfx1013
DRIVER_SRCS    :=                   # AMD driver is include-only (state in state.inc)
BAREMETAL_DEFINES := -DQWEN35_ENGINE -DGPU_TARGET_GFX1013
UNPORTED_BINS  := qwen35 multi-arch
```

## Step 2 — Bare-metal HAL driver

`baremetal/drivers/amd_gfx1013/`, implementing the 8-function contract from
`baremetal/hal/gpu_ops.inc`. AMD mechanisms differ fundamentally from NVIDIA:

| HAL fn | NVIDIA | AMD (gfx1013) |
|---|---|---|
| `gpu_pci_id_table` | GA10x SKUs | `1002:13fe` (see `pci_ids.inc`) |
| `init_hw()` | VBIOS FWSEC → SEC2 → GSP-RM → GMMU | **PSP/RLC autoload → MEC HQD → AQL** (TODO) |
| `alloc` | 2 MiB VRAM bump | GTT/coherent bump (`amd_hal.asm`) |
| `dma_copy` | copy engine + fence | GTT memcpy now; SDMA TODO |
| `submit_compute` | GPFIFO doorbell | **AQL** queue doorbell (TODO) |
| `wait_u64` | spin on semaphore | spin on completion signal + `GRBM_STATUS` |
| `fill_launch` | 256 B QMD | 64 B HSA AQL packet |
| `query_telemetry` | GSP RM RPC | `THM_TCON_CUR_TMP` + `GRBM_STATUS` |

Verified register map is in `amd_regs.inc` (IP bases from the live IP_DISCOVERY;
local offsets from `gc_10_1_0_offset.h`). GPUVM is a gfx10 4-level 9-bit radix
with 8-byte PTEs (`amd_gpuvm.asm`).

`loader.asm` includes the AMD driver under `%ifdef GPU_TARGET_GFX1013`; all other
targets keep the NVIDIA includes.

**Status:** MMIO, CU/WGP decode, GPUVM, alloc, DMA, AQL packet construction and
telemetry are implemented and host-unit-tested. Firmware/RLC/MEC/AQL bring-up is
**not** implemented; `driver_init_hw` returns 0 at that stage on purpose.

## Step 3 — ISA kernel pack

`kernels/gfx1013/`. Hand-written AMDGPU ISA assembled by LLVM's AMDGPU assembler
(the AMDGPU analogue of the NASM/SASS toolchain) into an amdhsa code object, then
packed by `pack.py` into a flat load image + manifest. The bare-metal HAL loads
the image and dispatches via AQL packets (`kernel_object = image_va + DESC_OFF`).

Decode set: `k_swiglu`, `k_argmax_p1`, `k_argmax_p2` (**done**);
`k_gemv_q8_0`, `k_rmsnorm`, `k_embed_q8_0`, `k_rope`, `k_attn`, `k_gemv_q4_k`
(TODO — see `kernels/gfx1013/README.md`).

gfx1013 gotchas that cost time and are already encoded in the source:
- VOPC/VOP2 use **implicit `vcc_lo`** (no `vcc` operand, unlike gfx9).
- VOPC src1 must be a VGPR/inline constant — no SGPR.
- Use `V_DOT4_I32_I8` for int8 dot products (no WMMA/Tensor cores on RDNA1).
- `global_load/store vdst, v_off32, s[base:base+1]` avoids 64-bit VGPR address math.

## Step 4 — Verify

```sh
cd 00-engine/kernels/gfx1013 && make && make verify     # structural ISA check
cd 00-engine/baremetal && nasm -f elf64 -I. -o build/amd_driver_smoke.o \
    tests/amd_driver_smoke.asm && ld -static -nostdlib -o build/amd_driver_smoke \
    build/amd_driver_smoke.o && ./build/amd_driver_smoke
cd 00-engine && make TARGET=amd-gfx1013
```

A full AMD `BOOTX64.EFI` needs target-general firmware/manifest staging (see
`bc250/TODO.md` P1-1). Numerical parity on silicon is **not yet done** — it needs
the AQL dispatch path (P0) or an explicitly Linux-assisted ROCm validation run.

## 40 CU — must be programmed by the HAL

The BC-250 ships with 16 of 40 CUs disabled. Enabling all 40 needs **both**:

1. `CC_GC_SHADER_ARRAY_CONFIG` (enumeration) — clear/zero as appropriate, and
2. `SPI_PG_ENABLE_STATIC_WGP_MASK = 0x1f` (dispatch gate) and
   `RLC_PG_ALWAYS_ON_WGP_MASK = 0x1f`.

A bare-metal driver can set all three directly (no `amdgpu` module, no UMR).
`amd_detect_cu_config` in `amd_mmio.asm` already decodes both the enumerated and
the dispatchable CU counts so the engine can scale to the real number present.

## Licensing / attribution

Community work reused or referenced (see `bc250/RESEARCH.md` for URLs and
verification status): duggasco (40 CU), akandr / GabriWar / anrp / VoodooMods
(ROCm fixes), GonzaloLombardi (CPU unlock, governor, tooling), filippor
(governor), elektricM (docs), hojnikb (Moraine resource lessons). Keep
attribution intact when reusing anything verbatim.
