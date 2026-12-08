# Next session: bring the RLC up through the PSP on the BC-250

You are continuing a bare-metal AMD BC-250 (gfx1013 / "Cyan Skillfish", APU, PCI
`1002:13fe`) GPU port. Goal of the overall project: run the `llm.asm` inference
engine on this board with no OS, no ROCm, no Linux — a UEFI application that
drives the GPU directly. Repo: `/home/dan/dev/llm.asm-bc250` (git branch `main`).
Read `bc250/PROJECT_STATUS.md`, `bc250/RESEARCH.md`, `bc250/PSP_PLAN.md`,
`bc250/BRINGUP_RUNBOOK.md` first — they are current and authoritative.

## Your task this session

Bring the RLC up through the PSP, in this order, on hardware:

1. `GFX_CMD_ID_LOAD_TOC` (0x20) — the missing command. Implementation notes with
   exact source references are at the end of `bc250/PSP_PLAN.md`. Short version:
   the TOC is an entry in `psp_11_0_8_sos.bin`'s `struct psp_fw_bin_desc` table
   with `fw_type == PSP_FW_TYPE_PSP_TOC`; the command payload at +28 is
   `{ toc_phy_addr_lo, toc_phy_addr_hi, toc_size }`; the response's `resp.tmr_size`
   (+880) is the TMR size the PSP wants.
2. `GFX_CMD_ID_LOAD_IP_FW` (0x06) with `fw_type = 8` (RLC_G), image at
   `ucode_offset` in `cyan_skillfish2_rlc.bin` from `AMD_FW.BIN`
   (`amd_psp_load_ip_fw` already exists).
3. `GFX_CMD_ID_AUTOLOAD_RLC` (0x21).
4. Assert success: `RLC_GPM_STAT[22] (RLC_EXEC_ROM_CODE) == 0` **and**
   `RLC_CNTL[0] == 1`. Then hand off to the existing `amd_cp`/`amd_mec`/`amd_aql`
   code and aim for the M2 gate: one AQL kernel + DMA readback.

## What is already proved on this silicon (do not re-derive)

- **Direct RLC ucode loading is impossible here.** Our writes stall inside the
  first 1024 dwords of `RLC_GPM_UCODE_DATA`, and the Linux kernel forced onto the
  same path (`amdgpu.fw_load_type=0`) fails with
  `amdgpu_ring_test_helper: ring kiq_0.2.1.0 test failed (-110)`. Do not retry it.
- **The PSP path works.** `amdgpu.fw_load_type=3` brings the GPU fully up
  (`card1`, `renderD128`). That boot is the reference implementation.
- **The PSP is already running an sOS** when our image starts:
  `MP0_SMN_C2PMSG_64 = 0x80000000` cold and `C2PMSG_81 = 0x002b4ba6` (non-zero =>
  `psp_v11_0_is_sos_alive`). No SOS/kdb/spl load is needed.
- **The PSP reaches memory only below 512 MiB** (the firmware GART aperture at
  `0x0-0x1FFFFFFF`). A ring at 6.4 GiB was accepted and then silently ignored; at
  `0x1FFFD000` it was processed (fence written, `resp.status = 0`).
  `amd_lowmem.asm` places buffers with `EFI_ALLOCATE_MAX_ADDRESS`.
- **`LOAD_IP_FW` before `LOAD_TOC` wedges the bus** (marker `0x8b7`, then silence).
  `AUTOLOAD_RLC` without loaded firmware is refused cleanly (`0xf037`,
  `C2PMSG_67 = 0x20` shows both frames consumed).
- **Register window is BAR5**, not BAR0 (`BAR0` is the 256 MiB framebuffer
  aperture). Already fixed; keep it that way.
- The board is **fused to 24 CU**; our unlock writes take effect
  (`CC_GC_SHADER_ARRAY_CONFIG 0xfff80000 -> 0xffe00000`).

## Hardware facts

- Board: `bc250@192.168.50.222` (ssh, key auth works). Its ESP is mounted at
  **`/boot`**; `/boot/efi` is a stale leftover *directory inside it* — never
  deploy there.
- `sudo` needs a password: call `request_secret` with `delivery: "file"` and run
  `sudo -S -p '' <cmd> < "$file"`. Tools are installed at `/root/bc250-tools/`.
- Firmware blobs live at `/lib/firmware/amdgpu/` (`.zst`; `zstd -d`).
- The platform `SetWatchdogTimer` is a **no-op**: a wedged MMIO stalls forever and
  only a physical power cycle recovers. Ask the human for one when needed, and
  tell them what you expect to see. A normal run comes back on its own in ~80 s.

## Working method (this is what made progress possible — keep to it)

1. Build: `make -C 00-engine/baremetal amd-efi TARGET=amd-gfx1013`
2. Host tests before hardware, always:
   `cd 00-engine/baremetal && nasm -Wall -f elf64 -I. -o /tmp/s.o tests/amd_driver_smoke.asm && ld -static -nostdlib -o /tmp/s /tmp/s.o && /tmp/s; echo $?`
   (exit 0 = pass; it has caught real bugs, including a stack bug in the
   bring-up). `python3 tests/reg_offsets.py` validates every register define
   against `gc_10_1_0_offset.h`.
3. Deploy: `/root/bc250-tools/bc250-deploy.sh <image>` — it resolves the real boot
   path from the boot config + `efibootmgr`, verifies the md5, and warns about the
   stale copies that once wasted a whole session.
4. Cycle: `/root/bc250-tools/bc250-cycle.sh arm-reboot LLM-ASM-BC250`. This arms a
   single boot through Limine's Boot Loader Interface variable
   `LoaderEntryOneShot` (never edit the firmware BootOrder), and
   `remember-linux` runs before every reboot so a wedge cannot become the boot
   target. Keep `\LLMDIAG` on the ESP while iterating: it stops the bring-up after
   the register dumps so a cycle cannot wedge (round trip ~80 s, no power cycle).
5. Read the evidence: `xxd /boot/LLMBOOT.DAT` (stage markers; `bc250-cycle.sh
   status` decodes them) and `python3 bc250/tools/decode_regdump.py /boot/LLMR*.DAT`
   (register dumps written before each risky step). **`/dev/mem` is denied and
   sysfs `resourceN` reads fail — the image's own dumps are the only way to see
   registers.**
6. One change per cycle, and record the measurement in `bc250/RESEARCH.md`.

## Pitfalls that cost time already

- The marker file holds only the **last** write, so a later failure code
  overwrites a finer one — encode distinctions in the final code or use distinct
  payload markers (`amd_boot_marker_val`).
- `alignb` misbehaves in this build (`unknown warning name: push`); use the
  loader's `reserve_align` macro in `.bss` instead.
- Any helper placed mid-function must not be reachable by fall-through (a bare
  `ret` before the epilogue corrupts the stack).
- Calling a helper that clobbers `eax` between a call and a `cmp` has bitten this
  codebase twice; store results in memory or a callee-saved register.
- `RLC_GPM_UCODE_ADDR/DATA` are **write-only** ports (readback is `0xffffffff`).
- `RLC_RLCS_BOOTLOAD_STATUS` is `0` even on a fully working GPU — it is not a
  success signal. `RLC_GPM_STAT[22]` is.

## Definition of done for this session

`RLC_GPM_STAT[22] == 0` with `RLC_CNTL[0] == 1`, reached from our own code with no
OS, documented in `bc250/RESEARCH.md` and committed. Stretch: one AQL kernel
dispatched with a DMA readback of its output.
