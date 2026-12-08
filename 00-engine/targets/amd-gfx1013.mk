# Target profile: AMD Cyan Skillfish BC-250 (gfx1013, RDNA1-class APU)
# Target SKU: AMD BC-250 [1002:13fe] — 8 Zen2 cores + 40 CUs (unlocked) + shared GDDR6
#
# Status: LINUX/ROCm+HIP backend bring-up + bare-metal AMD HAL (WIP, see PORTING_BC250.md).
# Notes:
#   - gfx1013 is NOT interchangeable with gfx1100 (RDNA3). It is an RDNA1-class part
#     (wave64, no WMMA/MMA matrix cores). ISA facts and community findings:
#     see docs/bc250/RESEARCH.md in this tree and 00-engine/PORTING_BC250.md.
#   - On the BC-250 there is effectively no dedicated VRAM: the OS exposes 512 MiB
#     VRAM + ~7.4 GiB GTT. The real weight pool is GTT (shared GDDR6).
#   - 40 CU requires BOTH the enumeration unlock (CC_GC_SHADER_ARRAY_CONFIG via the
#     patched amdgpu module param bc250_cc_write_mode=3) AND the SPI dispatch gate
#     (SPI_PG_ENABLE_STATIC_WGP_MASK=0x1f). The kernel pack scales with the detected CU count.

TARGET_NAME       := amd-gfx1013
GPU_VENDOR        := amd
GPU_ISA           := gfx1013
GPU_KERNEL_DIR    := gfx1013
SASS_ARCH         := GFX1013
GPU_DRIVER        := amd_gfx1013
# AMD bare-metal driver source objects. Empty: the amd_gfx1013 driver files are
# include-only (their state lives in baremetal/state.inc) and are assembled as
# part of loader.asm, not as standalone libgpu.so objects.
DRIVER_SRCS       :=
# AMD firmware blobs live on the ESP; the bare-metal loader stages them like GSP.DAT.
AMD_FIRMWARE      ?=
BAREMETAL_DEFINES := -DQWEN35_ENGINE -DGPU_TARGET_GFX1013
# qwen35-moe / multi-arch still carry NVIDIA-specific SASS in their base kernel dirs.
UNPORTED_BINS     := qwen35 multi-arch
