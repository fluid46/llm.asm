# PSP bring-up plan (the only path to a live CP on this board)

Written 2026-12-08, after the measurements in `RESEARCH.md` ("Register BAR",
"First silicon register truth", "Reference trace"). Everything here is either
verified on this board or quoted from the amdgpu source; nothing is assumed.

> ## CORRECTION (2026-12-08, later the same day)
>
> The original conclusion below — "LOAD_TOC is the missing command" — is wrong.
> Reading the board's own kernel source settles it:
>
> * The part is `CHIP_CYAN_SKILLFISH` `0x13FE`, which sets
>   `AMD_APU_IS_CYAN_SKILLFISH2`.
> * That selects `psp_early_init`'s `IP_VERSION(11,0,8)` case, which sets
>   `psp->autoload_supported = false` and calls `psp_v11_0_8_set_psp_funcs()`.
> * The `psp_v11_0_8` funcs table (`psp_v11_0_8.c`) has **no `init_microcode`**,
>   so `psp_init_microcode()` is a no-op: the kernel loads **no SOS**, so
>   `psp->toc.start_addr` stays NULL and **`psp_load_toc()` / `LOAD_TOC` are
>   never called**. Softened by measurement: the live
>   `amdgpu_firmware_info` shows `SOS feature version: 0` and
>   `TOC feature version: 0`.
> * With `autoload_supported == false`, `psp_load_non_psp_fw()` never calls
>   `psp_rlc_autoload_start()`, so **`AUTOLOAD_RLC` is never sent either**. The
>   board's clean `0xf037` refusal was the hardware agreeing.
>
> The working path is therefore:
>
> ```
> SETUP_TMR (4 MiB, PSP_TMR_ALIGNMENT)   GFX_CMD_ID_SETUP_TMR (0x05)
> LOAD_IP_FW each image                  GFX_CMD_ID_LOAD_IP_FW (0x06)
> gfx rlc_start  -> RLC_CNTL.RLC_ENABLE_F32 = 1
> ```
>
> The concrete defect that hid behind "LOAD_TOC": our `SETUP_TMR` payload was
> only `{lo, hi, size}`; amdgpu's `psp_prep_tmr_cmd_buf` also sets
> `bitfield.virt_phy_addr = 1` and `system_phy_addr`. That, plus a page-only
> TMR alignment, is the plausible cause of the `LOAD_IP_FW` bus wedge. Fixed in
> `amd_psp.asm` / `amd_lowmem.asm`; `amd_bringup.asm`'s PSP path now stops the
> RLC, disables CG/PG, sets SPM VMID `0xf`, and calls `rlc_start` instead of
> `AUTOLOAD_RLC`.
>
> Host-side proof: `tests/amd_psp_sim.asm` (run `make -C 00-engine/baremetal
> amd-tests`) models exactly this path and asserts it; `tests/amd_driver_smoke.asm`
> byte-checks the `SETUP_TMR` / `LOAD_IP_FW` command buffers. The rest of this
> file is kept for the protocol/measurement detail, which is still accurate.

## Why the PSP

| path | result on this board |
|---|---|
| direct RLC ucode load (our code) | stalls inside the first 1024 dwords of `RLC_GPM_UCODE_DATA` — the port never drains |
| `amdgpu.fw_load_type=0` (kernel forced direct) | `rlc_load_microcode` "succeeds" (it never verifies), CP never runs: `ring kiq_0.2.1.0 test failed (-110)` |
| `amdgpu.fw_load_type=3` (PSP + RLC autoload) | **GPU fully up**: `psp_v11_0_8`, TMR reserved, KIQ ring live, `card1`/`renderD128` |

So the RLC ucode is loaded by the PSP on this silicon, and our job is to speak to
the PSP, not to the RLC.

## Verified facts

- **Register BAR is BAR5** (`0xfe800000`, 512 KiB). The driver itself prints
  `register mmio base: 0xFE800000 / size: 524288`.
- **MP0 base is `0x16000`** (dword). Verified by reading the mailbox from our own
  image: `MP0+0x80` (`C2PMSG_64`) read `0x80000000`.
- **The sOS is already running and ready** when our image starts:
  `0x80000000` = response bit set, status bits 0, i.e.
  `(v & 0x8000ffff) == 0x80000000` — exactly what `psp_v11_0_ring_create()`
  waits for. **We do not need to load `psp_11_0_8_sos.bin`.**
- **No GPCOM ring exists yet**: `C2PMSG_67` (ring write pointer) reads 0.
- **TMR**: the driver logs `reserve 0x400000 from 0xf41f800000 for PSP TMR`
  (4 MiB inside the 512 MiB VRAM window at `0xf400000000`).

## Protocol (from amdgpu, psp_v11_0.c / amdgpu_psp.c / psp_gfx_if.h)

Ring create (`psp_v11_0_ring_create`, non-SR-IOV branch):

```
wait  C2PMSG_64 & 0x8000ffff == 0x80000000          # sOS ready
C2PMSG_69 = ring_phys_lo
C2PMSG_70 = ring_phys_hi
C2PMSG_71 = ring_size_bytes
C2PMSG_64 = PSP_RING_TYPE__KM << 16                 # = 2 << 16
delay ~20 ms
wait  C2PMSG_64 & 0x8000ffff == 0x80000000          # response
```

Submit (`psp_ring_cmd_submit`):

```
wptr = C2PMSG_67                                    # in dwords
frame = ring + (wptr / 16) * 64                     # frame is 64 bytes = 16 dwords
frame.cmd_buf_addr_lo/hi  = command buffer physical address
frame.fence_addr_lo/hi    = fence buffer physical address
frame.fence_value         = index (monotonic)
frame.vmid                = 0
C2PMSG_67 = (wptr + 16) % ring_size_dw
poll *fence (CPU read of the fence buffer) until == index
read cmd_resp.resp.status (offset 864) -> 0 = ok
```

Command buffer (`struct psp_gfx_cmd_resp`, 1 KiB, 4 KiB aligned):

```
+0    buf_size      = sizeof(struct psp_gfx_cmd_resp)
+4    buf_version   = PSP_GFX_CMD_BUF_VERSION
+8    cmd_id        = GFX_CMD_ID_AUTOLOAD_RLC (0x21)
+864  resp.status
```

## Measured progress (2026-12-08, hardware)

| step | result | evidence |
|---|---|---|
| PSP mailbox probe | sOS answering | `C2PMSG_64 = 0x80000000` cold |
| ring create | **accepted** | mailbox took `ring addr / size / 0x20000` |
| 6.4 GiB ring | **silently ignored** | tag-4 dump: `C2PMSG_69/70 = 0x1_800BA000`, fence never written |
| ring below the aperture | **processed** | `amd_alloc_low` -> `0x1FFFD000`; fence written, `resp.status == 0` |
| `AUTOLOAD_RLC` alone | accepted, RLC stays in ROM | `RLC_GPM_STAT[22]` never cleared |
| `SETUP_TMR` | **accepted** | marker `0x8b7` (result 1), TMR below the aperture |
| `LOAD_IP_FW(RLC_G)` without `LOAD_TOC` | **wedged the bus** | marker `0x8b7` then silence |
| `SETUP_TMR` then `AUTOLOAD_RLC` | **rejected, cleanly** | marker `0xf037`, `C2PMSG_67 = 0x20` (both frames consumed) |

### Last cycle's state (tag-4 dump)

```
MP0_SMN_C2PMSG_81 = 0x002b4ba6   non-zero -> sOS IS alive (psp_v11_0_is_sos_alive)
MP0_SMN_C2PMSG_67 = 0x00000020   two frames consumed: SETUP_TMR and AUTOLOAD_RLC
MP0_SMN_C2PMSG_69 = 0x1fffd000   ring, inside the 512 MiB aperture
RLC_CNTL          = 0            RLC never enabled
RLC_GPM_STAT      = 0x00f40016   still RLC_EXEC_ROM_CODE: no microcode running
```

So the PSP accepts a TMR and then **refuses `AUTOLOAD_RLC` with a status** - it has
nothing to autoload, because the graphics firmware was never placed in the TMR.
`LOAD_IP_FW` without a prior `LOAD_TOC` does not work either (it wedged).

**Conclusion: `GFX_CMD_ID_LOAD_TOC` (0x20) is the missing command.** It carries the
TOC that the sOS itself embeds (the driver copies it out of `psp_11_0_8_sos.bin`
via `adev->psp.toc`), tells the PSP where the IP images belong in the TMR, and is
what makes `LOAD_IP_FW` legal. The PSP's own status word for the rejected
autoload is now written as marker `0x8c2`, so the next cycle reads it rather than
guessing.

### Facts that replaced earlier guesses

- **The ring does not have to be in VRAM/TMR**: the PSP reached a ring in system
  RAM at `0x1FFFD000` and wrote its fence there. TMR reachability is therefore not
  the problem - *aperture* reachability is (`< 512 MiB`, the firmware GART).
- **`amd_alloc_low` uses `EFI_ALLOCATE_MAX_ADDRESS`.** Scanning the memory map for
  `EfiConventionalMemory` below 512 MiB finds nothing on this board; the low window
  is boot-services and loader data.
- **The PSP is already running an sOS** by the time we get control, so the SOS
  load can be skipped (`psp_v11_0_is_sos_alive` reads `C2PMSG_81 != 0`). To be
  confirmed by reading `C2PMSG_81` in the next cycle; `0x16091` is in the dump
  table for exactly that.

### Open questions

1. **Is `RLC_GPM_STAT[22]` the right completion signal after autoload?** It is
   `1` cold and `0` with the driver's working GPU, so yes - but the poll must be
   bounded and reported, never a silent spin.
2. **TOC.** The driver sends `GFX_CMD_ID_LOAD_TOC` (0x20) with the TOC it copies
   out of the SOS image *before* `LOAD_IP_FW`. We currently skip it. If the PSP
   needs the TOC to place the RLC image in TMR, this is the missing command; it
   needs `psp_11_0_8_sos.bin` on the ESP plus its header parse.
3. **What exactly wedged the bus** in the last cycle? Read the marker first: the
   step markers are `0x8b7/8/9` (TMR ok/timeout/status), `0x8b5` (IP fw sent),
   `0x8b2` (autoload accepted).

## Staged implementation

| stage | work | acceptance |
|---|---|---|
| P1 | TMR reachability self-test (read/write/readback 1 dword at `0xf41f800000`) | marker `0x8b0` ok / `0x8b1` fault, no PSP writes |
| P2 | `amd_psp_ring_create` (protocol above) | marker `0x8b2` ok / `0x8b3` timeout, `C2PMSG_67` readable |
| P3 | `amd_psp_submit(cmd_id)` + fence wait | command returns status 0 |
| P4 | `SETUP_TMR` -> `LOAD_IP_FW(RLC_G)` -> `AUTOLOAD_RLC` | `RLC_GPM_STAT[22] == 0` (microcode running, not ROM) and `RLC_CNTL.RLC_ENABLE_F32` |
| P5 | hand back to the existing `amd_cp`/`amd_mec`/`amd_aql` code | KIQ-equivalent ring test: one AQL kernel, DMA readback (the M2 gate) |

Every stage keeps the ESP evidence trail: `\LLMBOOT.DAT` markers plus
`\LLMR<tag>.DAT` register dumps (`bc250/tools/decode_regdump.py`), and
`\LLMDIAG` keeps a cycle from attempting the known-dead direct load so a run
costs no power cycle.


## Next implementation: LOAD_TOC (0x20) - handoff notes

Everything needed is identified; this is mechanical but touches the SOS binary.

**Where the TOC lives.** `psp_11_0_8_sos.bin` is a `psp_firmware_header_v1_0`
followed by a table of `struct psp_fw_bin_desc` entries
(`{ fw_type, offset_bytes, size_bytes, fw_version }`). Linux walks that table:

- `psp_init_sos_priv_fws()` / `parse_psp_v2_bin_descriptor()` (`amdgpu_psp.c`
  ~4536-4590): for each `desc`, `ucode_start_addr = sos_hdr +
  desc->offset_bytes + sos_hdr->header.ucode_array_offset_bytes`, and the entry
  with `fw_type == PSP_FW_TYPE_PSP_TOC` becomes
  `psp->toc = { start_addr, size_bytes }`.
- `psp_load_toc()` (~1050): copy those bytes into a low buffer, then
  `psp_prep_load_toc_cmd_buf(cmd, fw_pri_mc_addr, toc_size_bytes)` ->
  `GFX_CMD_ID_LOAD_TOC` (0x20), whose payload at +28 is
  `{ toc_phy_addr_lo, toc_phy_addr_hi, toc_size }`.
- The response's `resp.tmr_size` (+880) is the TMR size the PSP wants; the
  driver then allocates exactly that (it logs `reserve 0x400000 ... for PSP TMR`).

**Steps to implement**

1. Put `psp_11_0_8_sos.bin` on the ESP next to `AMD_FW.BIN` (it is at
   `/lib/firmware/amdgpu/` on the board, `.zst`; `zstd -d`). Extend
   `amd_stage_firmware`/`tools/amd_fw_pack.py` or stage it as a second file.
2. Parse the header: `header_size_bytes` (n) tells how many descriptors follow
   the 32-byte common header; find `fw_type == 1` (`PSP_FW_TYPE_PSP_TOC`), read
   `offset_bytes`/`size_bytes`.
3. Copy the TOC into a low (below-aperture) buffer via `amd_alloc_low`, send
   `LOAD_TOC`, read `resp.tmr_size` (+880) and log it as a marker payload.
4. Then `LOAD_IP_FW` (`fw_type = 8`, RLC_G) - `amd_psp_load_ip_fw` already
   exists - and finally `AUTOLOAD_RLC`.
5. Assert `RLC_GPM_STAT[22] == 0` and `RLC_CNTL[0] == 1`; the cold-vs-working
   table in `RESEARCH.md` is the reference for the rest.

**Do not** try `LOAD_IP_FW` before `LOAD_TOC` again: that wedged the bus (marker
`0x8b7`, then silence), while a clean rejection is available (`0xf037` plus the
PSP status word as marker `0x8c2`).
