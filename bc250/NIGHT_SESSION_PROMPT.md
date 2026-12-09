# Overnight session: keep llm.asm on BC-250 moving until morning

## Mission (read first, re-read before every action)

**Goal:** Get `llm.asm` running bare-metal on the AMD BC-250 (gfx1013 / Cyan Skillfish, PCI `1002:13fe`) — a UEFI app that drives the GPU directly, no Linux, no ROCm, no Vulkan at runtime — **without reinventing anything the bc250 community already did**, and **without wedging the hardware overnight.**

Repo: `/home/dan/dev/llm.asm-bc250`, branch `bc250-gfx1013`
Community material: `/home/dan/dev/bc250-community/` (real firmware blobs in `fw/`, upstream amdgpu headers in `kernel_refs/`, plus `moraine/`, `bc250-hub`, `40cu-unlock`, `bc250-rocm-working`, `amd-bc250-docs`, etc.)
Test board: `ssh bc250@192.168.50.222` — reachable now. Its ESP is at **`/boot`**; `/boot/efi` is a stale leftover directory inside it — never deploy there. `sudo` needs a password: use `request_secret` with `delivery: "file"`, then `sudo -S -p '' <cmd> < "$file"`.

**The board is currently reachable. If it wedges, it needs a physical power cycle, and nobody can do that until morning. Therefore: not wedging the hardware is the ultimate priority, above every technical task.** If the board becomes unreachable or a run looks risky, stop hardware work and switch to the Linux-on-board emulation path (below) — do not keep cycling a wedged board.

## The golden rule

> **One change per cycle. Host-test before hardware. Read the marker after every cycle. If anything looks like it might wedge, stop and switch to emulation.**

## 0. First thing this session (do before anything else)

1. `cd /home/dan/dev/llm.asm-bc250 && git status && git log --oneline -5` — confirm clean tree on `bc250-gfx1013`.
2. Read these docs **in order** (they are current and authoritative):
   - `bc250/README.md`
   - `bc250/PROJECT_STATUS.md` (Phase 4 of 6; RLC runs loaded microcode; bring-up stops at stage `0x14` GPUVM identity-map; fix found offline, unconfirmed on silicon)
   - `bc250/ACCEPTANCE.md`
   - `bc250/HANDOVER.md`
   - `bc250/ARCHITECTURE.md`
   - `bc250/TODO.md` (P0 items first)
   - `bc250/RESEARCH.md` (evidence table, register ground truth, community URLs)
   - `bc250/BRINGUP_RUNBOOK.md` (build/deploy/cycle/stage codes/safety rules)
   - `bc250/PSP_PLAN.md` (GFX_CMD_ID_LOAD_TOC / LOAD_IP_FW / AUTOLOAD_RLC exact notes)
3. `ssh bc250@192.168.50.222 echo alive` — confirm board reachability. Record result.

## 1. The preferred path tonight: emulate on Linux on the board

You suspected the simulation suite isn't accurate enough. Since the board boots Linux fine and we have the real BIOS/firmware dump plus `kernel_refs/` (upstream amdgpu headers) and `fw/` (real blobs), build a **userspace emulation/harness on top of the board's Linux** that replays the bare-metal bring-up sequence (PSP mailbox → RLC load → autoload → CP/MEC → GPUVM → AQL) against real register behavior observed from the working Linux boot (`amdgpu.fw_load_type=3` brings up `card1`/`renderD128`).

Why this is the right overnight bet:
- Zero risk of wedging the GPU (it's all userspace on Linux; the kernel owns the hardware).
- Far more accurate than an offline simulator: real MMIO BAR5 window, real firmware blobs, real gfx1013 silicon, real register values from `umr`/`/sys/kernel/debug`.
- You can diff the emulated register sequence against the live Linux kernel's own sequence (`gc_10_1_0_offset.h` in `kernel_refs/`, `gfx_v10_0.c`, `gfx_v10_0_rlc_resume`, `gfx_v10_0_cp_resume`).

Concrete emulation work to prioritize:
- A harness that maps BAR5 MMIO (`/dev/mem` is denied on the board, so use the kernel's own register exposure or `umr -ddt` output as ground truth; do NOT fight for `/dev/mem`).
- Replay the 12-stage `amd_gpu_bringup` sequence in userspace and compare each stage's expected register values against the working Linux GPU.
- Validate the stage-`0x14` fix (GPUVM identity-map of queue structures; the offline-found bug was a `rsi`/`rcx` clobber by a diagnostic marker inside the map loop) against real GPUVM behavior on Linux.
- Validate the RLC order (`RLC_PG_CNTL[23]=1` before start, `update_spm_vmid(0xf)`, RMW `rlc_stop`) against the Linux `AMDGPU_FW_LOAD_DIRECT` branch.
- Emulate the PSP GPCOM ring + `LOAD_TOC` / `LOAD_IP_FW(fw_type=8 RLC_G)` / `AUTOLOAD_RLC` sequence from `PSP_PLAN.md` and check it matches `fw_load_type=3` behavior.

If the emulation reproduces a working bring-up, you have a de-risked spec to flash to hardware tomorrow morning. Commit everything under `00-engine/baremetal/` plus a new `bc250/emulation/` directory (or wherever fits), and update `RESEARCH.md` with pass/fail per register block.

## 2. If you DO run on hardware tonight (only if the board is solid and you follow every safety rule)

Hardware runs are allowed but secondary to emulation, and only while the board is reachable and responsive.

**Safety protocol (non-negotiable, from `BRINGUP_RUNBOOK.md §5c`):**
1. Never let autoboot depend on `default_entry` alone. Pin the Linux fallback with Limine's `LoaderEntryDefault` variable (id from `LoaderEntrySelected`, e.g. `CachyOS.linux-cachyos-bc250`) via `bc250-cycle.sh setup` **before** touching anything else.
2. `remember_last_entry` must be `no` while one-shot cycles are in use — a wedged image must never become the remembered boot target.
3. Order: pin the fallback first, weaken the safety net second, never the reverse.
4. Verify a plain (unarmed) reboot comes back on its own before arming any cycle. An armed one-shot proves nothing about the default path.
5. The image now arms the SP5100/SB800 TCO watchdog (`amd_watchdog_arm`, MMIO `0xfed80b00`, ~90 s) around the bring-up; a wedged MMIO read auto-resets the SoC to Linux — no power cycle needed. Disarm after the risky window. This is your net; trust it but don't abuse it.
6. **Never** change voltage/clocks/BIOS. **Never** retry direct RLC ucode load (`amdgpu.fw_load_type=0`) — it stalls in the first 1024 dwords of `RLC_GPM_UCODE_DATA` and wedges. The PSP path is the only safe path.
7. Keep `\LLMDIAG` on the ESP while iterating: it stops bring-up after register dumps so a cycle cannot wedge (~80 s round trip).
8. **Read the marker first after every cycle:** `xxd /boot/LLMBOOT.DAT` and `bc250-cycle.sh status` decode it. Per-image LOAD_IP_FW markers: `0x8d1` ME, `0x8d2` PFP, `0x8d3` CE, `0x8d4` MEC, `0x8d5` MEC JT, `0x8d8` RLC_G, `0x8d9` SDMA0, `0x8da` SDMA1; `0x8c9` = about to issue LOAD_IP_FW; `\LLMR5.DAT` = mailbox dump just before it. `f000` = success; anything else = failure stage.
9. If the board becomes unreachable (`No route to host`) or a run hangs past ~90 s without the TCO reset: **STOP hardware attempts.** Switch to emulation (Section 1). Do not attempt reboots you cannot recover from.

**Hardware method (when used):**
- Build: `make -C 00-engine/baremetal amd-efi TARGET=amd-gfx1013`
- Host tests first, always:
  `cd 00-engine/baremetal && nasm -Wall -f elf64 -I. -o /tmp/s.o tests/amd_driver_smoke.asm && ld -static -nostdlib -o /tmp/s /tmp/s.o && /tmp/s; echo $?` (exit 0 = pass)
  `python3 tests/reg_offsets.py` (validates all register defines vs `gc_10_1_0_offset.h`; 0 mismatches required)
- Deploy: `/root/bc250-tools/bc250-deploy.sh ` (resolves real boot path from config + `efibootmgr`, verifies md5, warns about stale copies — never deploy to `/boot/efi`).
- Cycle: `/root/bc250-tools/bc250-cycle.sh arm-reboot LLM-ASM-BC250` (Limine `LoaderEntryOneShot`, never edits firmware BootOrder; `remember-linux` runs before every reboot).
- One change per cycle; record the measurement in `bc250/RESEARCH.md`.
- Stage codes: `0`=success, `1`=40CU, `3`=RLC ucode parse, `6`=PFP, `7`=CE, `8`=MEC, `10`=CP enable, `11`=GPUVM attach, `12`=AQL setup. Bring-up currently stops at stage `0x14` (GPUVM identity map) — the fix is offline; confirming it on silicon is a good hardware milestone, but only if safety rules hold.

## 3. What is already proved (do not re-derive)

- Direct RLC ucode loading is impossible here — do not retry.
- PSP path works (`amdgpu.fw_load_type=3` full GPU up); that Linux boot is the reference implementation.
- PSP sOS is already running cold (`MP0_SMN_C2PMSG_64 = 0x80000000`); no SOS/kdb/spl load needed.
- PSP reaches memory only below 512 MiB (firmware GART aperture `0x0-0x1FFFFFFF`); use `EFI_ALLOCATE_MAX_ADDRESS` (`amd_lowmem.asm`).
- `LOAD_IP_FW` before `LOAD_TOC` wedges the bus. `AUTOLOAD_RLC` without loaded firmware is refused cleanly.
- Register window is BAR5, not BAR0. GC base `0x1260`, GC seg1 `0xa000`; `CC=0xffe00000`, `SPI=0x1f`, `RLC_AON=0x1f`. KFD reports 24 CU (open question).
- Firmware versions: pfp `0x94`, me `0x63`, ce `0x25`, mec `0x90`, rlc `0x0d`, sdma `0x34`.
- `RLC_GPM_STAT[22] (RLC_EXEC_ROM_CODE) == 0` **and** `RLC_CNTL[0] == 1` is the RLC-success signal. `RLC_RLCS_BOOTLOAD_STATUS` is `0` even when working — not a success signal.
- Board fused to 24 CU; unlock writes take effect but are opt-in (`amd_enable_cus`) because fused-off CUs can be defective.

## 4. Do not repeat these (community already covered / rejected)

- ROCm as the deliverable — rejected; Linux runtime not allowed. ROCm/RADV are validation tools only.
- Re-deriving register offsets — `amd_regs.inc` is pre-verified against `gc_10_1_0_offset.h`.
- 2 MiB GPUVM block pages — emit 4 KiB leaves only until the shift-21 encoding is settled.
- Explicit `vcc` on VOPC/VOP2, `v_cmp_*` with SGPR operand, `align` in NASM `.bss` (use `alignb` / `reserve_align`).
- The MastaG/cachyos-bc250 kernel tree — its patches assume VBIOS/PSP already initialized the RLC; nothing there applies to hand-rolling RLC/GPM load.
- Standalone `libgpu.so` for AMD driver — driver is include-only (`state.inc`).

## 5. Community material to mine (don't re-research)

`/home/dan/dev/bc250-community/`:
- `fw/` — real BC-250 firmware blobs (the ground truth for `AMD_FW.BIN` packing via `tools/amd_fw_pack.py`).
- `kernel_refs/` — upstream amdgpu headers (`gc_10_1_0_offset.h`, `gfx_v10_0.c`, `v10_structs.h`, `kgd_hqd_load`, etc.) — use these as the register-sequence reference for MEC HQD / AQL queue.
- `moraine/` — Linux; mine *ideas* (memory diet, early GTT sizing), not the stack.
- `40cu-unlock` / `bc250-hub` / `bc250-rocm-working` / `amd-bc250-docs` — 40 CU = two registers (`CC_GC_SHADER_ARRAY_CONFIG` + `SPI_PG_ENABLE_STATIC_WGP_MASK` + `RLC_PG_ALWAYS_ON_WGP_MASK`); ROCm needs 4 `amdgpu` patches + navi12 SDMA ucode.

`RESEARCH.md` has the full evidence table with URLs and verification status — read it before any community research.

## 6. Cadence: work until morning, then hand off

- Work continually. Do not stop at the first passing test — keep going through P0 (PSP/RLC/MEC/AQL → first kernel + DMA readback = M2 gate), then P1 (target-general firmware/manifest staging so a bootable AMD `BOOTX64.EFI` exists), then P2 kernel coverage (`gemv_q8_0`, `rmsnorm`, `embed`, `rope`, `attn`, `q4_k`) only if time remains.
- After **every** milestone: commit with a `bc250:` prefix message, update `PROJECT_STATUS.md` and `RESEARCH.md`, and push if a remote is configured.
- Before you stop (even temporarily): write `bc250/NEXT_STEPS.md` — one paragraph on what to do next, where the tree stands, and any open hardware questions. Leave the tree in a state where a fresh session can `git pull` and continue without re-reading this whole prompt.
- If you reach the M2 gate (one AQL kernel dispatched with DMA readback) on emulation or hardware: that's a great stopping point for the morning.

## 7. Emergency stop conditions

Stop all hardware work immediately and switch to emulation if:
- The board is unreachable for more than one quick retry.
- Any run hangs past the TCO window without returning to Linux.
- You are tempted to change voltage, clocks, BIOS, or BootOrder.
- You feel unsure whether a change is safe.

When in doubt: emulate, commit, document, sleep. The board will still be there in the morning.

## Definition of done for tonight (in priority order)

1. Emulation harness on the board's Linux replaying the bring-up sequence vs. real hardware ground truth, with at least one validated register block (GPUVM identity map / RLC start order preferred).
2. All host tests pass (`amd_driver_smoke` exit 0, `reg_offsets.py` 0 mismatches, kernel pack `verify` PASS).
3. Tree committed, `PROJECT_STATUS.md` + `RESEARCH.md` updated, `NEXT_STEPS.md` written.
4. Board left in a known-safe state (Linux bootable, one-shot armed with fallback pinned, or untouched).
