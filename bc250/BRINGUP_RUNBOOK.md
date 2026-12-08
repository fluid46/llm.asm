# BC-250 hardware bring-up runbook

How to boot the AMD bare-metal image on a BC-250 and interpret what it reports.
Nothing here flashes BIOS, changes voltage, or reboots automatically.

## 1. Build the three artefacts

```sh
cd 00-engine/kernels/gfx1013 && make && make verify   # kernels_gfx1013.img
cd ../../baremetal && make amd-efi TARGET=amd-gfx1013  # BOOTX64_AMD.EFI
python3 tools/amd_fw_pack.py --out AMD_FW.BIN --dir <dir-with-cyan_skillfish2_*_bin>
```

`tools/amd_fw_pack.py` packs `cyan_skillfish2_{pfp,me,ce,mec,rlc,sdma,sdma1}.bin`
(into `AMD_FW.BIN`). The blobs are on the board at
`/lib/firmware/amdgpu/` (`.zst`; decompress with `zstd -d`).

## 2. Place them on the ESP

```
/boot/efi/EFI/llm-asm-bc250/BOOTX64.EFI     # from 00-engine/baremetal/build/
/boot/efi/EFI/llm-asm-bc250/AMD_FW.BIN      # packed firmware
/boot/efi/EFI/llm-asm-bc250/KERNELS.BIN     # kernels_gfx1013.img
```

Add a boot entry (reversible) and reboot when convenient:

```
efibootmgr -c -d /dev/nvme0n1 -p 1 -L llm-asm-bc250 \
  -l '\EFI\llm-asm-bc250\BOOTX64.EFI'
efibootmgr            # note the new BootNNNN; remove with: efibootmgr -b NNNN -B
```

Alternatively run `\EFI\llm-asm-bc250\BOOTX64.EFI` from the UEFI shell.

## 2b. "Did the image even run?" — ESP boot marker

Before ExitBootServices the image writes `\LLMBOOT.DAT` on the ESP (16 bytes:
`MBT1`, then a 32-bit stage, then 0x2026). The last stage reached is the evidence:

| stage | meaning |
|---|---|
| `e0` | image reached firmware staging (i.e. it really executed) |
| `e1` | entered `amd_early_init` (pre-exit GPU path) |
| `e2` | found the BC-250 GPU |

Read it from Linux after a boot attempt:

```sh
sudo xxd /boot/efi/LLMBOOT.DAT
# 00000000: 4d42 5431 e200 0000 2620 0000 0000 0000   MBT1....& ......
```

No file = the image never executed (boot selection / entry problem).

## 3. What you should see

The shared TUI/HUD on the 1280x800 GOP framebuffer (and COM1 if attached), plus
the AMD driver's probe lines:

```
AMD BC-250 BAR0=...
CC_GC_SHADER_ARRAY_CONFIG=0xffe00000  SPI_WGP_MASK=0x1f  RLC_AON_WGP_MASK=0x1f
ENUM_CU=40  DISPATCH_CU=40
TEMP_C=... GRBM_STATUS=...
*** 40 CU ACTIVE ... ***
GPU BRINGUP STAGE (0=ok)=0
```

`AMD_FW.BIN` / `KERNELS.BIN` absent is **not** fatal: staging is tolerant and
bring-up is skipped, so the image still boots to the TUI (G1).

## 4. Stage codes (`GPU BRINGUP STAGE`)

| code | stage | likely cause / next action |
|---|---|---|
| 0 | success | queue live; next is dispatching a kernel |
| 1 | 40 CU unlock | register write failure (unexpected) |
| 3 | RLC ucode parse | `AMD_FW.BIN` rlc header invalid |
| 5 | RLC autoload wait | `CP_STAT` nonzero or `RLC_RLCS_BOOTLOAD_STATUS.BOOTLOAD_COMPLETE` never set; check firmware/ RLC start order |
| 6 | PFP ucode | IC invalidate never completed, or PFP header bad |
| 7 | CE ucode | as 6 |
| 8 | MEC ucode | as 6; also confirm the MEC ME1/ME2 ucode registers on hardware |
| 10 | CP enable | `CP_STAT` did not reach 0 after unhalting ME/PFP/CE |
| 11 | GPUVM attach | invalidate engine-0 ACK never set |
| 12 | AQL setup | MQD/ring/EOP mapping or invalidate failed |

The code is printed from `amd_bringup_stage` (`drivers/amd_gfx1013/amd_probe.inc`
sets it after `amd_gpu_bringup`).

## 5. Open hardware questions (check these first)

1. **CU count.** The test board's KFD reports 24 CU while `SPI=0x1f`. Measure
   24 vs 40 with a compute-scaling test before trusting the CU figures.
2. **ME ucode registers.** gfx10.1 headers have no `CP_ME_UCODE_ADDR/DATA`; the
   bring-up deliberately skips ME and relies on MEC.
3. **AQL write pointer.** The driver submits doorbell-less by writing
   `CP_HQD_PQ_WPTR_LO`. Confirm `SLOT_BASED_WPTR=2` semantics on silicon.
4. **Identity mapping.** Bring-up stage 10b maps firmware/queue memory VA==PA.
   Confirm the firmware's pool pages are reachable (no IOMMU/GART remap).

## 6. Safety

- Do not change voltage/clocks as part of this runbook.
- 40 CU is gated on `amd_enable_cus`; some boards have defective unlocked CUs.
  If bring-up wedges the GPU, boot the normal OS and skip the CU unlock.
- A GPU fault may hang the CP; there is no reset path yet. Reboot to recover.