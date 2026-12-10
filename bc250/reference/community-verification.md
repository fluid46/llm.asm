# Community findings: what is proven here, what is only reported

Companion to `RESEARCH.md` §1. Same (V)/(R) discipline, plus the third class this
work added: (S) — proven from kernel source, not measured. Each row says what
*would* settle an (R), so the next hardware cycle has a target.

---

## 1. "40 CU needs two registers" — **partly wrong, and the correction matters**

| claim | class | evidence |
|---|---|---|
| the board ships fused to 24 CU | **(V)** | `CC_GC_SHADER_ARRAY_CONFIG = 0xfff80000` cold, read by our own image: `INACTIVE_WGPS[31:16] = 0xfff8` → 3 WGP/array → 24 CU |
| `CC_GC_SHADER_ARRAY_CONFIG` is at dword `0x0226f` | **(V)** | GC base `0x1260` + local `0x100f`; our write there is visible on readback |
| `SPI_PG_ENABLE_STATIC_WGP_MASK` = `0x1f` matters | **(V)** read/write, **(S)** meaning | live `0x1f`, cold `0xffff`; it is the SPI's **dispatch** gate, not enumeration |
| `RLC_PG_ALWAYS_ON_WGP_MASK` = `0x1f` matters | **(V)** read/write | live `0x1f`, cold `0x3`; RLC may then power-gate any WGP |
| clearing the CC fuse enumerates 40 CU | **(S)** | `gfx_v10_0_get_wgp_active_bitmap_per_sh()`: `~(~bitmask(max_cu_per_sh>>1) \| CC \| USER)`. With `max_cu_per_sh = 10` the fuse alone gives 24 and clearing it gives 40 |
| the patch makes it 40 for real | **(R)** | duggasco's A/B/A benchmark, 1.61× at 1500 MHz. Not reproduced here — no board, and it needs a patched `amdgpu` |

**Correction to the (R) claim as usually stated** ("write `CC = 0xffe00000` and
`SPI = 0x1f`"): the community patch does not write a mask, it writes **`0`** to
`CC_GC_SHADER_ARRAY_CONFIG` (see `duggasco/bc250-40cu-unlock`,
`patch/bc250-40cu-amdgpu.patch`, quoted in `linux-ground-truth/cu-masks.md`), and
only `0x1f` to SPI/RLC. Both encodings mean "5 WGP per array" because the field is
*inactive* WGP; they are not interchangeable in general (ours assumes exactly 16
WGPs exist, zeroing works for any WGP count).

**Still unexplained (V, ?):** our image reads `0xfff80000` cold on every boot, but
a Linux boot with amdgpu reads `0xffe00000`, and stock amdgpu only *reads* that
register. Candidates and the experiment that settles it are in
`linux-ground-truth/cu-masks.md`. Until then the live CC value is not a
trustworthy reference.

## 2. "Register window is BAR5, not BAR0" — **confirmed, twice**

- **(S)** `amdgpu_device.c`: `rmmio_base = pci_resource_start(pdev, 5)` for every
  asic >= Bonaire.
- **(V)** the board's own kernel log: `amdgpu: register mmio base: 0xFE800000`,
  `size: 524288` (512 KiB), and every register in `amd_regs.inc` reads and writes
  coherently at that base from our image.

`RESEARCH.md` §0's hardware table used to label that window **BAR0**. It is BAR5;
BAR0 is the 256 MiB framebuffer aperture at `0xc0000000`. Fixed there.

## 3. "GC base is `0x1260`" — **confirmed, plus the segment trap**

- **(V)** `umr -ddt` on the live board, and our own reads: `CC` at `0x226f`,
  `GRBM_STATUS` at `0x2004`, `SPI` at `0x24d7` all return sane values.
- **(S)** the headers carry `_BASE_IDX` per register: `RLC_*`, `CP_*` (including
  every `CP_HQD_*`), `GRBM_GFX_INDEX` and `CP_*_UCODE_*` are **segment 1**
  (`0xa000`), not segment 0. `CP_HQD_ACTIVE` is segment 0 (`0x1260+0x1fab =
  0x320b`), `CP_MEC_CNTL` is segment 0, `RLC_CNTL` is segment 1 — a mixed block,
  which is exactly how the "all RLC/CP are seg1" shortcut broke `CP_MEC_CNTL`.

The base table is now committed as `reference/ip-discovery.json` and
machine-checked (`00-engine/baremetal/tests/reg_offsets.py`).

## 4. Firmware versions — **confirmed by two independent reads**

| image | version | (V) our parser, on the real blobs | (V) `amdgpu_firmware_info` |
|---|---|---|---|
| PFP | `0x94` | ✅ | `PFP feature 32, fw 0x00000094` |
| ME | `0x63` | ✅ | `ME … 0x00000063` |
| CE | `0x25` | ✅ | `CE … 0x00000025` |
| MEC / MEC2 | `0x90` | ✅ | `MEC … 0x00000090`, `MEC2 … 0x00000090` |
| RLC | `0x0d` | ✅ | `RLC … 0x0000000d` |
| SDMA0/1 | `0x34` | ✅ | `SDMA0 feature 50, fw 0x00000034` |

Our parser reads them out of the vendor blobs with no kernel involved, and the
kernel reports the same six numbers from the same files — so the `AMD_FW.BIN`
container the loader stages holds the right images (raw kernel output:
`reference/amdgpu-firmware-info-2026-12-08.txt`).

## 5. "No TOC, no SOS, no autoload on this part" — **confirmed, and it was our own misdiagnosis**

- **(S)** `psp_v11_0_8` sets `autoload_supported = false`; the 11.0.8 funcs table
  has no `init_microcode`; `psp_rlc_autoload_start()` is therefore never called.
- **(V)** `amdgpu_firmware_info`: `SOS feature version: 0`, `TOC feature version: 0`.
- **(V)** a kprobe of the live kernel's `psp_cmd_submit_buf` shows `SETUP_TMR` plus
  ten `LOAD_IP_FW` frames and nothing else.

The earlier firmware doc in this project ("the PSP bootloader interface or the RLC
autoload path", `RESEARCH.md` §4) was wrong on the second half. Corrected.

## 6. Items still (R) only — nothing here contradicts them, nothing confirms them

| claim | why it stays (R) | what settles it |
|---|---|---|
| 40 CU gives ~1.6× at 1500 MHz | needs the patched driver + a benchmark; our bare-metal path has never had a running queue | one AQL kernel timed at 24 vs 40 CU |
| ROCm needs 4 driver changes (PASID flush, runlist flush, SVM fragments, CC) | Linux-only mechanism; the module on the board carries the params (V) but we cannot see the code | irrelevant for bare metal except as a list of "what the hardware needs"; our page-table path bypasses all four |
| navi12 SDMA microcode is required | our RLC comes up with the board's own blobs and SDMA is unused by our path | only matters if we use SDMA for copies |
| bandwidth ≈ 350 GB/s | never measured on this board | the same M2 bench with a memory-bound kernel |
| governor / SMU mailbox control | no SMU IP block is visible to amdgpu on this part (**V**, `dmesg` has no `mp0`) and `RLC_PG_CNTL[23]=1` is required to avoid the handshake | a bare-metal SMN probe, not a driver experiment |

## 7. One community claim that is simply not true for gfx10

"Microcode load = stream the whole blob into `CP_*_UCODE_DATA`." On gfx10 the blob
is copied to **GPU memory**, the engine's instruction cache is pointed at it
(`CP_*_IC_BASE_LO/HI`, `ADDRESS_CLAMP=1`), and only the **jump table** goes
through the ucode port. `linux-ground-truth/cp.md` has the source. Anyone porting
from a gfx8-era writeup into gfx10 will write 250 KiB into a port that expects
~900 dwords.
