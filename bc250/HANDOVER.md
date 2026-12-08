# HANDOVER — LLM.ASM AMD BC-250 (gfx1013) port

Written for another AI model or developer picking this up cold. It assumes **no
access to the conversation that produced this work**. Read this, then
`README.md`, `PROJECT_STATUS.md`, `ARCHITECTURE.md`, `TODO.md`, `RESEARCH.md`.

## 1. Where things are

| item | location |
|---|---|
| Repo | `/home/dan/dev/llm.asm-bc250` (git; `origin` = `https://github.com/alesha-pro/llm.asm`) |
| Branch | `bc250-gfx1013` |
| Started from upstream commit | `4329d9d` |
| Community clones | `/home/dan/dev/bc250-community/` (bc250-hub, 40cu-unlock, bc250-rocm, bc250-rocm-working, bc250-llm-setup, bc250, amd-bc250-docs, moraine; plus `kernel_refs/` = upstream amdgpu headers) |
| Test board | `ssh bc250@192.168.50.222` (user `bc250`, root via password). **Unreachable at hand-off** — see PROJECT_STATUS. |
| Dev toolchain | `clang` 23.1.5 / `llvm-mc` / `ld.lld` / `llvm-objdump`; `nasm` 2.16.03 at `~/.local/bin` (built locally, `PATH` may need `export PATH=$HOME/.local/bin:$PATH`); python3 |

## 2. What this port is (and is not)

It is a **bare-metal** port of `llm.asm` to the AMD BC-250 (`gfx1013`): the engine
must boot via UEFI and drive the GPU with no Linux, no ROCm, no Vulkan, no libc.
It **is not** a Linux/ROCm/Vulkan application. Linux is a development and
validation environment only. Every design decision must keep Linux out of the
runtime.

## 3. What has actually been implemented

1. **Target manifest** `00-engine/targets/amd-gfx1013.mk`.
2. **Bare-metal GPU HAL** `00-engine/baremetal/drivers/amd_gfx1013/`
   (`amd_regs.inc`, `amd_mmio.asm`, `amd_gpuvm.asm`, `amd_hal.asm`,
   `amd_probe.inc`, `pci_ids.inc`, `amd_data.inc`).
3. **Driver state** added to `baremetal/state.inc` under `%ifdef GPU_TARGET_GFX1013`.
4. **Loader/Makefile wiring**: target-guarded `%include`s in `loader.asm`;
   `DRIVER_SRCS ?=` in `baremetal/Makefile`. NVIDIA paths are byte-identical.
5. **Native gfx1013 ISA kernel pack** `00-engine/kernels/gfx1013/`
   (`kernels_gfx1013.s`, `pack.py`, `verify.py`, `Makefile`).
6. **Driver logic unit test** `00-engine/baremetal/tests/amd_driver_smoke.asm`.

## 4. What has been compiled / run / verified

| item | status |
|---|---|
| `make -C 00-engine/kernels/gfx1013` | ✅ builds (llvm-mc → ld.lld → pack.py) |
| `make -C 00-engine/kernels/gfx1013 verify` | ✅ PASS — 3 kernels, structural |
| `baremetal/tests/amd_driver_smoke.asm` | ✅ exit 0 (host x86-64) |
| `baremetal/tests/amd_probe_binfmt.asm` | ✅ compiles (`-f bin`, GUEST form; needs `-w-no-error=reloc-abs-dword -w-no-error=reloc-abs-qword` because the harness keeps state in separate sections) |
| `baremetal/tests/amd_fw_parse_test.asm` | ✅ all 7 real blobs parse |
| `make TARGET=nvidia-ga10x linux verify-static` | ✅ unchanged (regression check) |
| `make -C baremetal amd-efi TARGET=amd-gfx1013` | ✅ builds BOOTX64_AMD.EFI (PE32+) |
| `make TARGET=amd-gfx1013` | 🟡 kernel pack only |
| Verified on BC-250 silicon | ❌ **nothing** |
| Full LLM inference | ❌ |

**Do not claim GPU execution on the BC-250.** No kernel from this port has run on
the board. The smoke test exercises *host-side logic* against a synthetic MMIO
page; it does not touch the GPU.

## 5. What remains unfinished

See `TODO.md`. The critical path is **P0: bare-metal GPU init** — PSP/RLC/MEC
firmware bring-up and AQL queue enable, then the first executed kernel. Until
that exists there is no GPU acceleration at all.

Also unfinished: target-general firmware/manifest staging (P1-1) so an AMD
`BOOTX64.EFI` can be produced; HUD telemetry wiring (P1-2); kernel coverage
(P2: `gemv_q8_0`, `rmsnorm`, `embed`, `rope`, `attn`, `q4_k`).

## 6. Files modified / added (relative to upstream `4329d9d`)

**Added**
- `00-engine/targets/amd-gfx1013.mk`
- `00-engine/baremetal/drivers/amd_gfx1013/{amd_regs.inc,amd_mmio.asm,amd_gpuvm.asm,amd_hal.asm,amd_probe.inc,pci_ids.inc,amd_data.inc,README.md}`
- `00-engine/baremetal/tests/amd_driver_smoke.asm`
- `00-engine/baremetal/tests/amd_probe_binfmt.asm`
- `00-engine/baremetal/tests/amd_fw_parse_test.asm`
- `00-engine/baremetal/tests/amd_fw_container_test.asm`
- `00-engine/baremetal/tools/amd_fw_pack.py` (AMD_FW.BIN packer)
- `00-engine/baremetal/drivers/amd_gfx1013/amd_compat.inc` (NVIDIA-symbol stubs so the AMD image links)
- `00-engine/kernels/gfx1013/{kernels_gfx1013.s,pack.py,verify.py,Makefile,README.md}`
- `bc250/{README.md,PROJECT_STATUS.md,ARCHITECTURE.md,RESEARCH.md,TODO.md,HANDOVER.md}`
- `00-engine/PORTING_BC250.md`

**Modified (minimal, target-guarded)**
- `00-engine/baremetal/loader.asm` — `%ifndef GPU_TARGET_GFX1013 … %else <amd> %endif`
  around the driver includes; AMD data include in the data region.
- `00-engine/baremetal/state.inc` — AMD state block under `%ifdef GPU_TARGET_GFX1013`.
- `00-engine/baremetal/Makefile` — `DRIVER_SRCS ?=`, `GPU := $(DRIVER_SRCS)`,
  `all: … $(if $(OBJECTS),build/libgpu.so)`, target-aware object rule deps.

## 7. Tools / versions required

- `nasm` ≥ 2.16 (`~/.local/bin/nasm`)
- LLVM 23 (`llvm-mc`, `ld.lld`, `llvm-objdump`) — AMDGPU assembler/linker
- `python3` ≥ 3.7
- Optional (validation only): `umr` on the board, `llvm-mca`
- Optional (research): upstream Linux `amdgpu` headers (see `bc250-community/kernel_refs/`)

## 8. Relevant community material (do not re-research from scratch)

`bc250/RESEARCH.md` has the full evidence table with URLs and verification status.
Highlights:
- **40 CU = two registers** (`CC_GC_SHADER_ARRAY_CONFIG` + `SPI_PG_ENABLE_STATIC_WGP_MASK`,
  plus `RLC_PG_ALWAYS_ON_WGP_MASK`) — duggasco.
- **ROCm needs 4 `amdgpu` patches** (40 CU, PASID MMIO flush, runlist flush,
  4 KiB SVM fragments) + navi12 SDMA microcode — akandr/GabriWar/anrp/VoodooMods.
- **Register offsets** are pre-verified in `amd_regs.inc` (don't re-derive).
- **Moraine** is Linux; mine its *ideas* (memory diet, early GTT sizing), not its stack.

## 9. Failed / rejected approaches (don't repeat)

- **ROS/ROCm as the deliverable** — rejected by the project owner: it makes Linux
  a mandatory runtime. ROCm/RADV are validation tools only.
- **Standalone `libgpu.so` objects for the AMD driver** — the AMD driver references
  loader-only state (`state.inc`), so it is *include-only*. An `AMD_STATE_EXTERN`
  define exists for a hypothetical standalone build, but `DRIVER_SRCS` is empty.
- **2 MiB GPUVM block pages** — the block-vs-PDE encoding at the shift-21 level is
  ambiguous on gfx10; `amd_gpuvm` emits 4 KiB leaves only until that is settled.
- **Explicit `vcc` operands on gfx1013 VOPC/VOP2** — invalid; gfx10 uses implicit
  `vcc_lo`. Caused the first kernel-pack assembler failures.
- **`v_cmp_*` with an SGPR operand** — invalid on gfx10; copy scalar bounds to a
  VGPR first.
- **`align` in a NASM `.bss`** — use `alignb`.

## 9b. Hardware run (now unblocked structurally)

See `bc250/BRINGUP_RUNBOOK.md`. Build `BOOTX64_AMD.EFI`, `AMD_FW.BIN`
(`tools/amd_fw_pack.py`) and `KERNELS.BIN` (`kernels_gfx1013.img`), copy all three
to the ESP, add a boot entry, and read the `GPU BRINGUP STAGE (0=ok)=` line. The
stage table maps a failure to the exact primitive.

## 10. Do this first (suggested order)

1. Read `bc250/TODO.md` P0 and pick the PSP-vs-RLC-autoload path.
2. Implement **P0-6** (40 CU registers) — it is small and independent.
3. Implement **P0-2/P0-3** (MEC HQD + AQL queue) using
   `bc250-community/kernel_refs/gfx_v10_0.c` as the register-sequence reference.
4. Port the RLC start + clear-state + MEC HQD chain (P0-2) using `amd_cp.asm` as
the pattern; then get **P0-5** (one kernel, DMA-readback) — the `M2 PASS` gate.
5. Then P1-1 so a bootable AMD image exists.

## 11. Gotchas

- The test board's shell is `fish` for the user (watch for fancy-LS output in logs).
- `sudo` on the board needs a password (`sudo -S`); there is no passwordless sudo.
- The board's `amdgpu` already has `bc250_*` params, but `bc250_cc_write_mode=0`.
- KFD reports 24 CU on that board — see the open question in `RESEARCH.md` §0.
- `0x226f` is a *dword* offset; byte offset = `offset*4`.
- Preserve upstream `README.md` and history; put port docs in `bc250/`.
