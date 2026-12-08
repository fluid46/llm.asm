# LLM.ASM — AMD BC-250 (gfx1013) Bare-Metal Port

This directory documents the **AMD BC-250 port of `llm.asm`**. It is the single
source of project state for anyone (human or another AI model) resuming the work.

> **Read in this order:** `README.md` (this file) → `PROJECT_STATUS.md` →
> `ACCEPTANCE.md` → `HANDOVER.md` → `ARCHITECTURE.md` → `TODO.md` → `RESEARCH.md`.

## Project purpose

Extend the existing `llm.asm` **bare-metal, assembly-oriented** engine so that it
boots and runs LLM inference **directly on the AMD BC-250** ("Cyan Skillfish",
`gfx1013`) with **no Linux, no ROCm, no Vulkan, no `libc`** at runtime — the same
approach the upstream project takes on NVIDIA Ampere via
[`00-engine/PORTING_GPU.md`](../00-engine/PORTING_GPU.md).

The finished system must:

- boot via UEFI and run its own native assembly OS/runtime;
- manage CPU cores and physical memory directly;
- initialise and control the AMD GPU itself (firmware, GPUVM, RLC/MEC, AQL);
- execute GPU compute kernels directly;
- load GGUF models, manage weights + KV cache, run inference;
- expose the functionality already in `llm.asm` (TUI/HUD, GGUF streamer, HTTP API).

**Linux is a development/verification environment only** (hardware discovery, ROCm
experimentation, numerical validation, benchmarking). It is **never** a runtime
dependency of the deliverable.

## Upstream source

- Repository: <https://github.com/alesha-pro/llm.asm>
- Port started from upstream commit: **`4329d9d`**
  (`docs: enforce strict one-PR-one-feature policy and add PR template (#158)`)
- Local clone: `/home/dan/dev/llm.asm-bc250` (remote `origin` = upstream, kept intact)
- Development branch: **`bc250-gfx1013`**

## AMD BC-250 target

| property | value |
|---|---|
| PCI ID | `1002:13fe` (GPU function; host bridge in `pci_list`) |
| GPU | Cyan Skillfish, GC **10.1.3** (`gfx1013`), RDNA1-class, **wave64** |
| CPU | 8 × Zen2 cores / 16 threads (community unlock active on the test board) |
| CUs | **40** physical; requires CC enumeration unlock **and** SPI dispatch gate |
| Memory | 16 GB shared GDDR6, ~350 GB/s; OS sees 512 MiB "VRAM" + ~7.4 GiB GTT |
| Firmware | `cyan_skillfish2_{pfp,me,ce,mec,mec2,rlc,sdma,sdma1}.bin` |

## Current implementation status (short form)

See [`PROJECT_STATUS.md`](PROJECT_STATUS.md) for the authoritative, up-to-date list.

- ✅ AMD target manifest `00-engine/targets/amd-gfx1013.mk`
- ✅ AMD bare-metal GPU HAL `00-engine/baremetal/drivers/amd_gfx1013/`
  (compiles; MMIO, CU/WGP decode, GPUVM page tables, alloc, DMA, AQL packet,
  telemetry; **logic unit-tested on the dev host**)
- ✅ Firmware header parser + CP microcode loader (`amd_fw.asm`, `amd_cp.asm`),
  verified against the real blobs / unit-tested register sequence
- ✅ Native gfx1013 ISA kernel pack `00-engine/kernels/gfx1013/`
  (4 kernels assembled + structurally verified; rest tracked in `TODO.md`)
- 🟡 **Bootable AMD image**: `make -C 00-engine/baremetal amd-efi TARGET=amd-gfx1013`
  produces a PE32+ `BOOTX64_AMD.EFI` that runs the AMD probe/telemetry + shared
  TUI. Model payload staging is stubbed (`amd_compat.inc`), so it cannot load a
  model yet.
- ❌ **Not done:** clear-state, ME/PFP enable, MEC HQD queues, AQL queue enable —
  the rest of the bare-metal GPU bring-up. `driver_init_hw` returns 0 at this stage **on purpose**
  rather than reporting a fabricated success.

**The bare-metal GPU path does not yet execute kernels on silicon.** Nothing in
this port has been validated on BC-250 silicon yet.

## Build

```sh
# Native gfx1013 kernel pack (needs llvm-mc, ld.lld, python3)
cd 00-engine/kernels/gfx1013 && make && make verify

# AMD driver logic unit test (host x86-64, nasm + ld)
cd 00-engine/baremetal
nasm -f elf64 -I. -o build/amd_driver_smoke.o tests/amd_driver_smoke.asm
ld -static -nostdlib -o build/amd_driver_smoke build/amd_driver_smoke.o
./build/amd_driver_smoke      # exit 0 = pass

# AMD driver integration compile check (loader -f bin / GUEST form)
nasm -Wall -Werror -f bin tests/amd_probe_binfmt.asm -o /tmp/amd_probe.bin

# Firmware header parser against the real BC-250 blobs
nasm -f elf64 -I. -o build/amd_fw_parse_test.o tests/amd_fw_parse_test.asm
ld -static -nostdlib -o build/amd_fw_parse_test build/amd_fw_parse_test.o
./build/amd_fw_parse_test /path/to/cyan_skillfish2_pfp.bin   # exit 0 = valid

# Whole-engine target (kernel pack + driver presence)
cd 00-engine && make TARGET=amd-gfx1013

# Bootable AMD UEFI image (probe + TUI; model staging still stubbed)
cd 00-engine/baremetal && make amd-efi TARGET=amd-gfx1013
```

A full AMD `BOOTX64.EFI` is **not** buildable yet (the loader's EFI manifest /
GSP blob staging is still NVIDIA-shaped). See `TODO.md`.

## Testing

- `kernels/gfx1013`: `make verify` (structural ISA check).
- `baremetal/tests/amd_driver_smoke.asm`: functional test of the driver logic.
- On real hardware (temporary, Linux-assisted): the test board runs
  `7.3.6-3.453-cachyos-bc250` with a community-patched `amdgpu`; used read-only for
  register/discovery ground truth. See `RESEARCH.md`.

## Known limitations

- No bare-metal GPU init yet (PSP/RLC/MEC/AQL). This is the critical blocker.
- Kernel pack has 3 of the required decode kernels; ISA execution unverified.
- gfx1013 is RDNA1-class: **no matrix cores**; use `V_DOT*` (int8/fp16 dot)
  equivalents, not gfx11 WMMA assumptions.
- 512 MiB VRAM carve-out means model weights must live in **GTT** (shared), not VRAM.

## Repository layout (AMD additions)

```
00-engine/targets/amd-gfx1013.mk                 target manifest
00-engine/PORTING_BC250.md                       porting guide (this target)
00-engine/baremetal/drivers/amd_gfx1013/         bare-metal GPU HAL + probe
00-engine/baremetal/tests/amd_driver_smoke.asm   host-side driver logic test
00-engine/kernels/gfx1013/                       native AMDGPU ISA kernel pack
bc250/                                           project docs (this directory)
```

Preserved upstream components: UEFI loader, GGUF streamer, model loader, KV cache,
scheduler, TUI/HUD, HTTP server — none of these are modified beyond target-guarded
`%include`s.
