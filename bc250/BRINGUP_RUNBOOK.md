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
`MBT1`, then a 32-bit stage, then the RLC ucode version and ucode size). The last
stage reached is the evidence. Markers go through the ESP (file I/O), never
through the GPU, so the last record on disk survives a wedged MMIO read.

| stage | meaning |
|---|---|
| `e0` | image reached firmware staging (i.e. it really executed) |
| `e1` | entered `amd_early_init` (pre-exit GPU path) |
| `e2` | found the BC-250 GPU |
| `e6` | `AMD_FW.BIN` found and re-staged |
| `e8` | about to enter `amd_gpu_bringup` |
| `ea` | platform watchdog armed (90 s) for the risky window |
| `81`..`8c` | bring-up stage entered (see §4) |
| `8311` / `8312` | before / after `RLC_GPM_UCODE_ADDR = 0x2000` |
| `8320`+ | RLC ucode stream progress, one marker per 1024 dwords (~6 here) |
| `8313` / `8314` | after the last ucode dword / after the version write |
| `851` / `852` | bootload probe says complete / not complete (diagnostic) |
| `f000`..`f00c` | bring-up returned: `f000` = success, else the failure stage |
| `e9` | bring-up returned and the stage was recorded |

A hang at `8312` means the first ucode dword write wedged (RLC not listening);
`84` is RLC start, `85` the bootload probe.

Read it from Linux after a boot attempt:

```sh
sudo xxd /boot/efi/LLMBOOT.DAT
# 00000000: 4d42 5431 0000 f000 0d00 0000 005c 0000  MBT1.........\..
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
| 5 | *no longer produced* | the RLC bootload probe is diagnostic only now (`851`/`852` in the marker) |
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

## 5b. Init order: amdgpu (gfx_v10_0.c) vs the bare-metal sequence

The bring-up follows `gfx_v10_0_hw_init` → `gfx_v10_0_rlc_resume` →
`gfx_v10_0_cp_resume`, using the **`AMDGPU_FW_LOAD_DIRECT` branch** of
`rlc_resume` — the only branch that applies with no PSP in the picture.

| amdgpu (DIRECT) | here | note |
|---|---|---|
| `amdgpu_pm_load_smu_firmware` | **not possible** | see below |
| `gfx_v10_0_constants_init` (GRBM_CNTL timeout, RB setup, SH_MEM_*) | skipped | not required for RLC/CP bring-up; needed before running shaders |
| `rlc_stop` (RMW clear `RLC_ENABLE_F32`) | `amd_rlc_stop` | now a read-modify-write, not a whole-register zero |
| `RLC_CGCG_CGLS_CTRL = 0`, `RLC_PG_CNTL = 0` | `amd_rlc_disable_cg_pg` | same |
| `rlc_load_microcode` | `amd_rlc_load` | same register stream, now with ESP progress markers |
| `init_csb` | **skipped** | needs the real `gfx10_cs_data` buffer contents (TODO); CSIB is left untouched, not pointed at garbage |
| `update_spm_vmid_internal(0xf)` | `amd_rlc_spm_vmid` | new; SPM traffic can no longer fault on a live VMID |
| `rlc_start` = `rlc_smu_handshake_cntl(false)` then `RLC_ENABLE_F32 = 1` | `amd_rlc_start` | **the missing step before this round**: `RLC_PG_CNTL[23] = 1` |
| *(no autoload wait in DIRECT)* | diagnostic probe only | `RLC_RLCS_BOOTLOAD_STATUS` is the PSP-autoload bit; it is reported (`851`/`852`), not enforced |

**Why `RLC_PG_CNTL[23]` matters here and not in Linux.** amdgpu's comment on
`gfx_v10_0_hw_init` is explicit: "For gfx 10, rlc firmware loading relies on smu
firmware is loaded firstly". Linux has already booted the SMU before it touches
the RLC, so the RLC's SMU handshakes get answered. Bare metal has no SMU
firmware, so with bit 23 clear the RLC can sit waiting for an ack that never
arrives — a plausible explanation for a wedge at or just after RLC start.

**Not the same problem as the community repos.** The MastaG/cachyos-bc250 tree
is a kernel, and its `bc250-*` patches (40 CU, VM flush, TLB, KFD) all assume the
VBIOS/PSP already initialized the RLC. Nothing there applies to hand-rolling the
RLC/GPM ucode load.

## 5c. Boot-cycle safety rules (learned the hard way)

These exist because a config edit that looked harmless left the board sitting at
the Limine menu, which over ssh is indistinguishable from a dead machine.

1. **Never let autoboot depend on `default_entry` alone.** Limine treats an index
   that does not name a bootable entry as "set but unusable": it prints
   "Default entry is not valid, booting to menu" and waits for a key. Pin the
   fallback with the Boot Loader Interface `LoaderEntryDefault` variable, using
   the id Limine itself reports in `LoaderEntrySelected`
   (`CachyOS.linux-cachyos-bc250` on this install). `bc250-cycle.sh setup` does
   this now, and does it *before* touching anything else.
2. **`remember_last_entry` must be `no`** while one-shot cycles are in use, or a
   wedged image becomes the remembered entry and every power cycle re-selects it.
3. **Order**: pin the fallback first, weaken the safety net second, never the
   other way round.
4. **Verify a plain reboot before arming a cycle.** Any change that affects
   autoboot must be proven by an unarmed reboot that comes back on its own.
   A boot that was armed with a one-shot proves nothing about the default path.
5. **The platform watchdog is a no-op; the FCH TCO is not.** `SetWatchdogTimer`
   stayed wedged for minutes, so the image now arms the SP5100/SB800 **TCO**
   instead (`amd_watchdog_arm`, MMIO `0xfed80b00`, 90 s around the bring-up,
   bit2 cleared = reset). A wedged MMIO read then auto-resets the SoC after
   ~90 s and the board lands on Linux on its own — no power cycle. Disarm is
   `amd_watchdog_arm(0)` after the risky window. The next boot lands on Linux
   because the one-shot was consumed.

6. **Read the marker first after any cycle.** `bc250-cycle.sh status` decodes it;
   per-image `LOAD_IP_FW` markers are keyed by fw_type: `0x8d1` ME, `0x8d2` PFP,
   `0x8d3` CE, `0x8d4` MEC, `0x8d5` MEC JT, `0x8d8` RLC_G, `0x8d9` SDMA0,
   `0x8da` SDMA1; `0x8c9` is "about to issue LOAD_IP_FW" and `\LLMR5.DAT` is
   the mailbox dump just before it.

## 6. Safety

- Do not change voltage/clocks as part of this runbook.
- 40 CU is gated on `amd_enable_cus`; some boards have defective unlocked CUs.
  If bring-up wedges the GPU, boot the normal OS and skip the CU unlock.
- A GPU fault may hang the CP; there is no reset path yet. Reboot to recover.