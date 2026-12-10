# MP0 — the PSP mailbox (gfx1013 / Cyan Skillfish)

The PSP runs before anything we write. It is the only entity that can load the
CP/RLC microcode into this part (see `../RESEARCH.md` "The working RLC path"),
so the whole bring-up depends on talking to it through eight registers in the
MP0 block.

**Block:** `mp_SmuMp0_SmnDec`, base `0x16000` (V — live IP discovery, and our own
image reads `C2PMSG_64 = 0x80000000` there).
Header: `mp_11_0_8_offset.h` (`mp0.IP_VERSION = 11.0.8` matches
`psp_early_init()` for `CHIP_CYAN_SKILLFISH`).

| register | local | **abs** | cold (V) | live (V) | who writes | meaning |
|---|---|---|---|---|---|---|
| `MP0_SMN_C2PMSG_64` | `0x080` | `0x16080` | `0x80000000` | `0x80020000` (idle) | we do | "sOS ready for ring creation" (bit 31) → then ring type `<< 16`; later the GPCOM **fence** the PSP echoes |
| `MP0_SMN_C2PMSG_67` | `0x083` | `0x16083` | `0` | `0x90`/`0x20` (mid-ring) | we do | GPCOM ring **write pointer in dwords** |
| `MP0_SMN_C2PMSG_69` | `0x085` | `0x16085` | `0` | `0x1fffd000` | we do | ring GPU address **lo** |
| `MP0_SMN_C2PMSG_70` | `0x086` | `0x16086` | `0` | `0` | we do | ring GPU address **hi** |
| `MP0_SMN_C2PMSG_71` | `0x087` | `0x16087` | `0` | `0x1000` | we do | ring **size in bytes** |
| `MP0_SMN_C2PMSG_81` | `0x091` | `0x16091` | (not in cold dump) | `0x002b5e06` | PSP | sOS sign-of-life. `!= 0` means the sOS is alive |
| `MP0_SMN_C2PMSG_35` | `0x063` | `0x16063` | `0xffffffff` | `0xffffffff` | bootloader | generic command / message register, bit 31 = ready |
| `MP0_SMN_C2PMSG_36` | `0x064` | `0x16064` | `0xffffffff` | `0xffffffff` | bootloader | generic data register |

`0xffffffff` on 35/36 is not a fault: the bootloader half of the mailbox is
dead once the sOS owns the PSP, which is exactly what these parts do.

## The ring-creation handshake (S, every field matched by our own image — V)

`psp_v11_0_ring_create()` (MP0 KM ring path):

```
wait C2PMSG_64 & 0x80000000            # sOS ready for ring creation
C2PMSG_69 = lower_32_bits(ring_mc)     # ring address, MC (GPU) view
C2PMSG_70 = upper_32_bits(ring_mc)
C2PMSG_71 = ring_size                  # bytes
C2PMSG_64 = ring_type << 16            # 2 = PSP_RING_TYPE__KM
mdelay(20)
wait (C2PMSG_64 & 0x8000ffff) == 0x80000000
```

Then submit (`psp_v11_0_ring_submit`): write a 64-byte frame at
`ring_wptr & (size/64 - 1)`, then `C2PMSG_67 = wptr` (dwords), then poll the
frame's `fence` field until the PSP writes it back, and check
`resp.status == 0`. That fence echo is the only proof the PSP consumed anything.

**The 512 MiB trap (V, measured).** The PSP reaches memory only through the
firmware's GART aperture (~512 MiB). A ring above it is *accepted* — the ring
registers are written, no error — and then silently ignored. Our ring at
`0x1FFFD000` (510 MiB) works; a ring at 6.4 GiB never got a fence back.
`amd_lowmem.asm` (`EFI_ALLOCATE_MAX_ADDRESS`) is the fix.

## Non-PSP firmware loads: the two commands that are NOT sent on this part

`psp_v11_0_8.c` sets `autoload_supported = false` and its `psp_funcs` table has
no `init_microcode`, so:

- no SOS is loaded (`psp->sos.fw` stays empty) → `toc.start_addr` stays NULL →
  `psp_load_toc()` is **never called** → `LOAD_TOC (0x20)` is never sent;
- `psp_rlc_autoload_start()` is only called from `psp_load_non_psp_fw()` when
  `autoload_supported` is true → `AUTOLOAD_RLC (0x21)` is **never sent**.

Confirmed on the board: `amdgpu_firmware_info` reports `SOS feature version: 0`,
`TOC feature version: 0` (`reference/amdgpu-firmware-info-2026-12-08.txt`), and a
kprobe capture of the live kernel's `psp_cmd_submit_buf` shows exactly
`SETUP_TMR` + ten `LOAD_IP_FW` frames and nothing else
(`reference/psp-kernel-trace-2026-12-09.txt`).

The driver still defines `AMD_PSP_CMD_LOAD_TOC`/`AUTOLOAD_RLC`; they are
unreachable in the sequence and must stay that way (both were tried on silicon
in December and `AUTOLOAD_RLC` was rejected by the PSP with `0xf037`).

## `SETUP_TMR` payload (S)

`psp_prep_tmr_cmd_buf()` writes:

```
bitfield.bitfields = 0
bitfield.virt_phy_addr = 1                    # <- the field we were missing
system_phy_addr_lo/hi                         # TMR location
size
```

`PSP_TMR_ALIGNMENT` is `0x100000` (1 MiB) and `PSP_TMR_SIZE()` is 4 MiB for
everything except Aldebaran — page-aligned is not enough. Live TMR on this board: `0xf41f800000`, 4 MiB (`reference/pspc-live-state-2026-12-08.txt`).

## `LOAD_IP_FW` order (V, from the kernel's own command stream)

`SDMA0, SDMA1, CP_CE, CP_PFP, CP_ME, CP_MEC1, CP_MEC1_JT, CP_MEC2, CP_MEC2_JT, RLC_G`

with the GART addresses the PSP assigns (`reference/pspc-live-state-2026-12-08.txt`).
Our image sends **eight** of those ten — `SDMA0, SDMA1, CP_CE, CP_PFP, CP_ME,
CP_MEC1, CP_MEC1_JT, RLC_G` — and then the RLC runs loaded microcode (see
`rlc.md`), which is the end-to-end proof that this half of the bring-up is right.
The two it omits are `CP_MEC2` and `CP_MEC2_JT`: the board's container has no
`mec2` image (the kernel's does, via the `mec2 -> mec` alias), and the MEC1 pipes
cover compute. That is a known, harmless difference; MEC2 would only matter if we
wanted its own pipe set.

## Why PSP mode does not need our own CP/RLC ucode loads

`gfx_v10_0_cp_resume()` calls `gfx_v10_0_cp_gfx_load_microcode()` only when
`adev->firmware.load_type != AMDGPU_FW_LOAD_PSP`; in PSP mode the PSP's
`LOAD_IP_FW` has already put the images where the CP fetches them. The bare-metal
driver runs stages 6-8 anyway (they were enabled when the MEC block appeared dead).
That is harmless if the writes land in the same place, but it is *not* what the
kernel does — see `../bringup-sequence.md` §"stages 6-8" for the open question.

## `mec2.bin` is not a missing image (workqueue item D, 2026-12-10)

Pulled `cyan_skillfish2_mec2.bin` off the board (`/lib/firmware/amdgpu/…zst`) and
compared:

```
01a5687ad3997ead6fc090aee2ff76df  cyan_skillfish2_mec2.bin   (268592 bytes)
01a5687ad3997ead6fc090aee2ff76df  cyan_skillfish2_mec.bin    (268592 bytes)
```

**Byte-identical.** That matches the upstream fallback patch the community research
found: on this part MEC2's image is MEC's image. So the gap is not a missing blob —
staging `mec2.bin` separately would send the same 262 KB twice to no effect.

The real gap is **two missing `LOAD_IP_FW` frames**. Our stage sends 8; the kernel
sends 10:

| ours (from the PSPSIM trace) | type | kernel extra |
|---|---|---|
| SDMA0 `0x09`, SDMA1 `0x0a`, CE `0x03`, PFP `0x02`, ME `0x01`, MEC `0x04`, MEC_ME1 `0x05`, RLC_G `0x08` | | **CP_MEC2**, **MEC2_JT** |

Whether those two matter for a MEC1 compute queue is unproven — the pointer is there
in the kernel order and costs two frames — but the type constants must be pinned from
`amdgpu_psp.h` rather than inferred. The observed values are contiguous (`0x04/0x05`
for MEC/MEC_ME1), which *suggests* `0x06/0x07`, and that is exactly the kind of
suggestion that has cost cycles before: do not encode it without the header.

Blob saved to `/home/dan/dev/bc250-community/fw/cyan_skillfish2_mec2.bin` for the
record even though it duplicates mec.

## `psp_gfx_fw_type` pinned from the header (workqueue item G, 2026-12-10)

Source: `drivers/gpu/drm/amd/amdgpu/psp_gfx_if.h`, `enum psp_gfx_fw_type`.

```
GFX_FW_TYPE_NONE       = 0
GFX_FW_TYPE_CP_ME      = 1    /* CP-ME              VG + RV */
GFX_FW_TYPE_CP_PFP     = 2    /* CP-PFP             VG + RV */
GFX_FW_TYPE_CP_CE      = 3    /* CP-CE              VG + RV */
GFX_FW_TYPE_CP_MEC     = 4    /* CP-MEC FW          VG + RV */
GFX_FW_TYPE_CP_MEC_ME1 = 5    /* CP-MEC Jump Table 1 VG + RV */
GFX_FW_TYPE_CP_MEC_ME2 = 6    /* CP-MEC Jump Table 2 VG ONLY */
GFX_FW_TYPE_RLC_V      = 7    /* RLC-V              VG */
GFX_FW_TYPE_RLC_G      = 8    /* RLC-G              VG + RV */
GFX_FW_TYPE_SDMA0      = 9    /* SDMA0              VG + RV */
GFX_FW_TYPE_SDMA1      = 10   /* SDMA1              VG */
```

Three consequences, and two of them contradict what the work queue assumed:

1. **There is no `CP_MEC2` firmware type at all.** The MEC2 *hardware* exists and
   `CP_MEC_CNTL` has `MEC_ME2_HALT` bits, but the PSP has no "load MEC2 microcode"
   type. So "we are missing CP_MEC2 + MEC2_JT, two frames" is wrong in its naming.
   Our `AMD_PSP_FW_MEC_ME1 = 5` is `CP_MEC_ME1` = MEC jump table 1 - correct as sent.
2. **`CP_MEC_ME2 = 6` is annotated VG only** (Vega), i.e. not a Navi/gfx10 type.
   Sending it on gfx1013 would be inventing a frame the kernel's own comment says is
   for Vega. The enum therefore does *not* justify adding it.
3. Our type map already matches the enum exactly: `0x01..0x05`, `0x08`, `0x09`,
   `0x0a`. Nothing is misnumbered.

So the "8 frames where the kernel sends 10" premise needs to be re-derived from the
actual gfx10 PSP load path rather than assumed; the enum gives no support for adding
frames. Leave the stage alone until that is settled - two extra frames is cheap, but
sending a Vega-only type to a Navi part is exactly the kind of invented write that has
cost cycles.

## The real type mapping, and the "10 vs 8 frames" (workqueue item H, 2026-12-10)

From `amdgpu_psp.c` (`amdgpu_ucode_get_fw_type`), which is the authority item G was
looking for:

```c
case AMDGPU_UCODE_ID_CP_MEC1:     *type = GFX_FW_TYPE_CP_MEC;      /* 4 */
case AMDGPU_UCODE_ID_CP_MEC1_JT:  *type = GFX_FW_TYPE_CP_MEC_ME1;  /* 5 */
case AMDGPU_UCODE_ID_CP_MEC2:     *type = GFX_FW_TYPE_CP_MEC;      /* 4  <-- same type */
case AMDGPU_UCODE_ID_CP_MEC2_JT:  *type = GFX_FW_TYPE_CP_MEC_ME2;  /* 6 */
```

So the two frames we are missing are:

| frame | type | image |
|---|---|---|
| CP_MEC2 | **4** (`GFX_FW_TYPE_CP_MEC`, the *same* type MEC1 uses) | `cyan_skillfish2_mec2.bin`, which is byte-identical to `mec.bin` |
| CP_MEC2_JT | **6** (`GFX_FW_TYPE_CP_MEC_ME2`) | the MEC2 jump table |

This corrects two earlier readings:

- Item G concluded "there is no CP_MEC2 firmware type, and CP_MEC_ME2 is annotated VG
  only, so do not send it". The first half is right but misleading: the *type* is
  absent because MEC2's microcode reuses `CP_MEC`. The second half was wrong as an
  argument - this mapping is unconditional in `amdgpu_psp.c`, not family-gated. Family
  gating lives in whether the MEC2 ucode blobs are loaded at all, not in the type map.
- The research note's phrase "CP_MEC2 + MEC2_JT" was right about the *frames* and wrong
  about the types.

**Still unproven:** whether sending them changes anything for a MEC1 compute queue. Two
frames is cheap, and the mapping is now cited rather than inferred, so this is safe to
add - but it stays a candidate, not a fix.
