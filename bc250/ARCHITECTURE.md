# ARCHITECTURE — AMD BC-250 (gfx1013) port

Documents only what exists. Where something is not implemented, it says so.

## 1. Upstream LLM.ASM architecture (preserved)

`llm.asm` separates hardware-specific GPU code from model-agnostic components
(`00-engine/PORTING_GPU.md`):

```
UEFI loader  →  hal/gpu_ops.inc (8-function contract)  →  drivers/<vendor_arch>/
                                                        →  kernels/<isa>/
GGUF streamer, model loader, KV cache, scheduler, TUI+HUD, HTTP server  (unchanged)
```

The 8-function bare-metal GPU HAL contract (`baremetal/hal/gpu_ops.inc`):

| fn | responsibility |
|---|---|
| `gpu_pci_id_table` | 24 B PIC-safe per-SKU entries (id, flags, name/arch/tdp offsets) |
| `init_hw()` | cold-boot the GPU; populate `m1_usable_fb`, `m2_vram_{base,cur,limit}` |
| `alloc(size, flags)` | `flags&2` → coherent CPU+GPU sysmem (PA == GPU VA); else GPU pool |
| `dma_copy(dst, src, bytes)` | weight upload + completion wait |
| `submit_compute(pb_va, dwords)` | ring the compute queue |
| `wait_u64(sem, target)` | spin on a 64-bit semaphore; sample busy for the HUD |
| `fill_launch(...)` | build the hardware launch descriptor (NVIDIA QMD / AMD AQL / Xe batch) |
| `query_telemetry()` | update `hud_temp_c`, `hud_pstate_num`, VRAM counters |

`PORTING_GPU.md`'s four steps: (1) target manifest, (2) HAL driver, (3) ISA
kernel pack, (4) verify + PR. This port follows exactly that shape.

## 2. AMD-specific additions

### 2.1 Target manifest — `00-engine/targets/amd-gfx1013.mk`

```make
TARGET_NAME    := amd-gfx1013
GPU_VENDOR     := amd
GPU_ISA        := gfx1013
GPU_KERNEL_DIR := gfx1013
GPU_DRIVER     := amd_gfx1013
DRIVER_SRCS    :=                       # AMD driver is include-only
BAREMETAL_DEFINES := -DQWEN35_ENGINE -DGPU_TARGET_GFX1013
UNPORTED_BINS  := qwen35 multi-arch
```

`baremetal/Makefile` gained two additive changes so a target can supply its own
driver object list and so an empty list is legal:
`DRIVER_SRCS ?= r610_rpc radix3 vbios_fwsec gmmu_v2` → `GPU := $(DRIVER_SRCS)`,
and `all: … $(if $(OBJECTS),build/libgpu.so)`.

`loader.asm` gained target-guarded `%include`s: the whole NVIDIA driver block is
now `%ifndef GPU_TARGET_GFX1013 … %else <amd> … %endif`. For every existing
target the `%ifndef` is true, so the NVIDIA path is byte-identical.

### 2.2 Bare-metal GPU HAL — `00-engine/baremetal/drivers/amd_gfx1013/`

| file | role | state |
|---|---|---|
| `amd_regs.inc` | gfx1013 register map (verified bases + local offsets), `api` macro | ✅ |
| `amd_mmio.asm` | BAR0 MMIO (dword offsets), `GRBM_GFX_INDEX` instance select/broadcast, CU/WGP decode | ✅ |
| `amd_gpuvm.asm` | gfx10 4-level 8-byte-entry page tables; arena allocator; map + walk | ✅ |
| `amd_hal.asm` | 8-function HAL, HSA AQL packet builder, bump allocator, DMA memcpy, telemetry, NVIDIA-RM HUD shims | ✅ (init stops at Phase 4) |
| `amd_fw.asm` | amdgpu firmware header parser (`amd_fw_parse`) | ✅ verified vs real blobs |
| `amd_cp.asm` | CP microcode load (`amd_cp_load_pfp/ce/mec1/mec2`) from `gfx_v10_0_cp_gfx_load_*` | ✅ sequence unit-tested |
| `amd_rlc.asm` | RLC ucode load/start/stop/disable-CG+PG/autoload-wait/CSIB from `gfx_v10_0_rlc_*` | ✅ sequence unit-tested |
| `amd_vm.asm` | GPUVM context attach + engine-0 TLB invalidate; CP ME/PFP/CE enable; HQD block load | ✅ sequence unit-tested |
| `amd_aql.asm` | `v10_compute_mqd` builder + AQL queue setup + doorbell-less submit | ✅ unit-tested |
| `amd_bringup.asm` | `amd_gpu_bringup(ctx)` orchestration with stage codes 1..12 | ✅ walked on a synthetic BAR0 |
| `amd_probe.inc` | `gpu_probe` for the loader; PCI enable; prints CU/temp/GRBM | ✅ |
| `pci_ids.inc` | `gpu_pci_id_table` entry for `1002:13fe` | ✅ |
| `amd_data.inc` | console strings (included in the image data region) | ✅ |
| `README.md` | driver status + outstanding firmware/init work | ✅ |

**Why AMD mechanisms differ from NVIDIA:** no GSP-RM/RPC. The gfx10 path is
PSP firmware → RLC autoload → MEC HQD queues → **AQL** dispatch (the gfx10
arithmetic queue is AQL, not PM4). GPUVM uses a 4-level 9-bit radix with 8-byte
PTEs (`V,S,SNOOPED,EXEC,READ,WRITE,FRAG[11:7],PDE_PTE[54],MTYPE[59:57]`).
Coherency: GTT memory is CPU-coherent, so `dma_copy` is a memcpy while a real
SDMA path is TODO.


### SOC15 register segments (important)

gfx10 registers carry a `_BASE_IDX`. GC segment 0 = `0x1260`, segment 1 =
`0xa000`, segment 2 = `0x2402c00` (from the live `IP_DISCOVERY`). `CC_GC_*`,
`SPI_PG_*`, `GC_USER_*` and `GRBM_STATUS` are segment 0; `RLC_*`,
`GRBM_GFX_INDEX` and **all** `CP_*` are segment 1. `amd_regs.inc` and
`amd_cp.asm` apply the correct base per register. (Getting this wrong was a real
bug found and fixed; it is why "GC offset 0x226f" and "CP at 0xf814" coexist.)

### 2.3 Native ISA kernel pack — `00-engine/kernels/gfx1013/`

- `kernels_gfx1013.s` — hand-written AMDGPU ISA (gfx1013). Assembled by
  `llvm-mc -triple amdgcn-amd-amdhsa -mcpu=gfx1013`, linked by `ld.lld` into an
  amdhsa code object. This is the AMDGPU analogue of `sm86/` + `sass_sm86.inc`
  (the vendor ISA toolchain, not a compiler).
- `pack.py` — converts the code object into a **self-describing flat load image**:
  a `GFXK` header (magic/version/count/total + per-kernel name/desc/code/size)
  followed at a 4 KiB boundary by `.rodata` descriptors + `.text` at their ELF
  vaddrs (so each descriptor's signed `entry_byte_offset` stays valid). The
  bare-metal driver finds kernels at runtime with `amd_kern_lookup`.
- `verify.py` — structural verification via `llvm-objdump`.
- `Makefile` — `make` / `make verify` / `make clean`.

Kernarg ABI and the kernel table are in `kernels/gfx1013/README.md`.

### 2.4 Kernel dispatch (the AMD analogue of the QMD)

`fill_launch` builds a 64-byte HSA AQL kernel-dispatch packet:
`header = type(2) | barrier<<8`, `setup = kernarg|completion`,
`kernel_object = image_va + <K>_DESC_OFF`, `kernarg_address`, workgroup/grid
sizes, `completion_signal`. `submit_compute` rings the queue doorbell — **once
Phase 4 programmes the MEC queue** (currently `amd_aql_doorbell == 0`, so submit
is a no-op).

## 3. ROCm integration

**None, by design (final decision).** ROCm was evaluated as a way to maximise the
board's compute on Linux, but it is Linux-only and cannot be a dependency of a
zero-OS product. A stock `rocm-hip-sdk` install was attempted on the test board
and failed cleanly (missing mirror packages; nothing installed), and the decision
is to stay on the native bare-metal path. There is no ROCm, HSA, HIP or Vulkan
dependency anywhere in `00-engine/`.

## 4. RADV / Vulkan integration

**None, by design** (same reasoning). RADV is available on the test board and is a
candidate *validation* path only. The final engine must not require a Vulkan
loader or a Linux DRM device.

## 5. Memory management (BC-250 specifics)

- **One shared 16 GB GDDR6 pool.** "VRAM" and "system RAM" are the same chips;
  the split is a BIOS/ driver choice, not hardware partitioning. The board
  reports `MemTotal 15 566 640 kB` (~14.85 GiB) because firmware reserves and the
  UMA frame buffer are carved out of the same DRAM.
- The three GPU-side numbers are **all policy, and all overridable** - do not
  read them as the hardware's limits:

  | number | value here | set by |
  |---|---|---|
  | "VRAM" | 512 MiB | the **UMA split in BIOS** (chosen as 512M on this board) |
  | GTT *pool* | 7600 MiB (the `N of GTT memory ready` log line) | `amdgpu.gttsize=-1` -> `ttm_tt_pages_limit()` = **half of RAM** |
  | GART *aperture* | 512 MiB | `amdgpu.gart_size=-1` -> gfx10 default `512 << 20` (gmc_v10_0_sw_init) |

  `amdgpu_gtt_mgr_init` builds its allocator over `gart_size - 512 KiB`, so with
  defaults the GPU can address only ~511.5 MiB of that 7.6 GiB pool. Raising
  `amdgpu.gart_size` (MB) is what makes a large GTT window real.
- **For the bare-metal driver this is a design input, not a constraint.** We
  build the page tables (`amd_gpuvm.asm`), so the GPU-visible window is whatever
  we map, sized from the loader's memory map. The ~512 MiB ceiling we hit with
  the PSP is the *firmware's* GART aperture (why `amd_lowmem.asm` places PSP
  buffers below 512 MiB); it does not bound our own GPUVM mappings.
- `driver_alloc` has two paths: coherent CPU+GPU sysmem (identity-mapped,
  page-aligned) and a GTT/VRAM bump allocator (2 MiB-aligned).
- `amd_gpuvm.asm` provides page tables for GPU VAs; the arena is a contiguous
  CPU block that is also GPU-visible; page 0 is the root (PDB0).
- Outstanding: pick and document the GPU-visible window size the loader will
  offer (Phase 4/6), and make `driver_alloc` allocate against it.

## 6. Important interfaces

- HAL: `baremetal/hal/gpu_ops.inc` (unchanged contract).
- Driver entry used by the loader: `gpu_probe` (also used by the console `c_gpu` command).
- Driver HAL entry points: `driver_init_hw`, `driver_alloc`, `driver_dma_copy`,
  `driver_submit_compute`, `driver_wait_u64`, `driver_fill_launch`,
  `driver_query_telemetry` (names taken from `drivers/template/driver.inc`).
- GPUVM: `amd_gpuvm_init/map/walk`.
- Kernel pack: `kernels/gfx1013/build/kernels_gfx1013.{img,inc,json}`.

## 7. Architectural decisions

1. **Follow `PORTING_GPU.md`; extend, do not redesign.** Additive files only,
   target-guarded shared-code changes.
2. **Do not fabricate bring-up.** `driver_init_hw` returns failure past the
   implemented stages instead of claiming success.
3. **No Linux runtime dependency.** ROCm/RADV/Vulkan appear only in docs/test
   plans, never in shipped code.
4. **Verified register provenance.** Every offset in `amd_regs.inc` traces to the
   live board's `IP_DISCOVERY` or `gc_10_1_0_offset.h`.
5. **Kernel pack is data, not tooling.** The pack is a flat image + manifest so
   the bare-metal loader needs no ELF or runtime.
6. **AQL, not PM4**, for gfx10 compute dispatch (matches the hardware).
