# Research brief for a delegated agent — BC-250 register ground truth

Refactored 2026-12-10 from an earlier draft. The earlier draft assumed the
emulation harness was the end goal and that the bring-up still stopped at stage
`0x14`; both are stale. Corrected here so a researcher does not re-derive what is
already proven, or document a command sequence this board never sends.

---

## Mission

Produce verified, register-level ground truth and a correct bring-up spec, so the
port converges with fewer hardware cycles. **The emulation harness already exists
and works** — extend its data, do not rebuild it. No hardware boots. Research,
verification and documentation only.

The end goal of the project is `llm.asm` inference running bare-metal on the
BC-250. The harness is a means to that end (it saves hardware cycles), not the
deliverable.

## Current state — read these first, they are authoritative

1. `bc250/PROJECT_STATUS.md` — phase, milestone history, M2 gate state.
2. `bc250/NEXT_STEPS.md` — the three ordered next actions.
3. `bc250/RESEARCH.md` §0b (memory model), §0c (live-reference emulation).
4. `bc250/plans/2026-12-09-board-cycle-plan.md` — cycle plan, decision trees, the
   audit findings list.

**Where it actually stands:**

- The bring-up **completes on silicon** (`\LLMBOOT.DAT` = `0xf000`): PSP GPCOM
  path, `LOAD_IP_FW` ×7, RLC running loaded microcode (`RLC_CNTL[0]=1`,
  `RLC_GPM_STAT[22]=0`), CP enable, GPUVM map + attach, AQL HQD load.
- The frontier is the **M2 gate**: one AQL kernel dispatched, result read back.
  It fails with a completion timeout.
- The last measurement that matters: the queue goes **ACTIVE** with our ring base
  and our `PQ_CONTROL`, our `CP_HQD_PQ_WPTR_LO` write **lands**, and
  `CP_HQD_PQ_RPTR` **stays 0** — the CP never fetched. `kgd_hqd_load()` starts the
  EOP fetcher and arms the wptr poller *before* enabling the queue; the driver now
  does the same and that is what is being tested.

## Corrections to the earlier draft (important — these cost cycles)

1. **`LOAD_TOC` (0x20) and `AUTOLOAD_RLC` (0x21) are never sent on this board.**
   `psp_v11_0_8` sets `autoload_supported = false` and its funcs table has no
   `init_microcode`, so no SOS is loaded, `psp->toc.start_addr` stays NULL and
   `psp_load_toc()` is never called. Do not document them as the path.
   The real order is: `SETUP_TMR` → `LOAD_IP_FW` ×7 (SDMA0, SDMA1, CP_CE,
   CP_PFP, CP_ME, CP_MEC1, MEC1_JT, CP_MEC2, MEC2_JT, RLC_G) → RLC
   stop / CG+PG off / SPM vmid 0xf / `rlc_start` → **CP ucode loads (stages 6-8,
   the driver does these itself)** → CP enable → GPUVM identity map → GPUVM
   attach → AQL HQD load (block, doorbell enable, poller arm, EOP fetcher,
   `CP_HQD_ACTIVE`) → dispatch.
2. **Stage `0x14` is long fixed.** It was a diagnostic marker clobbering
   `rsi`/`rcx` inside the map loop; it has a host test (`test_bringup_mapped`).
   Do not re-investigate it.
3. **"Cold vs post-init register values" cannot be produced by rebooting** —
   rebooting is forbidden. Cold data already exists and is authoritative:
   `bc250/reference/run1-tag1-cold.dat`, `run2-tag1-cold-with-psp-mailbox.dat`
   and the image's own `\LLMR1.DAT`. Use them.
4. **The register bible partly exists.** `tests/reg_offsets.py` already validates
   61 defines in `amd_regs.inc` against `gc_10_1_0_offset.h` with **0
   mismatches**. Extend it to *every* define, keep 0 mismatches, and report.
5. **umr specifics (saves hours).** Register paths are
   `cyan_skillfish.gfx1013.<REGNAME>`, uppercase as in the header. Per-queue and
   HQD registers need `umr --sbank <me> <pipe> <queue> <vmid>` (ME 1 = first MEC
   pipe); without it you read a different queue file and everything looks zero.
   `/dev/mem` is denied (`IO_STRICT_DEVMEM`) and sysfs BAR reads fail — umr is the
   only path. `umr -lb` lists the blocks; `umr --user-queue` dumps a KFD queue
   (there is none on this board by default).
6. **The harness** is `bc250/emulation/`: `read_live.py` (runs on the board as
   root, read-only), `report.py` (offline; parses shifts/masks out of
   `gc_10_1_0_sh_mask.h`, so no bit table is hand-transcribed) and the committed
   snapshot `live-2026-12-10.tsv`. Extend the snapshot and the `EXPECT` /
   `KNOWN_DIFFS` tables.

## Work

**Phase 1 — broaden the live capture (zero risk, read-only).** Extend
`bc250/emulation/read_live.py` and the snapshot to cover, per block:
PSP (`mp01108`: `C2PMSG_64/67/69/70/71/81`), RLC (`rlc_cntl`, `rlc_gpm_stat`,
`rlc_rlcs_bootload_status`, `rlc_spm_mc_cntl`, `rlc_csigb_*`), CP
(`cp_stat`, `cp_me_cntl`, `cp_mec_cntl`, `cp_max_context`, `cp_device_id`), the
full 56-dword HQD window under `--sbank 1 0 0 0`, GPUVM (`gcvM_context0_*`,
`gcvM_invalidate_eng0_*`), and the memory/shader block (`grbm_cntl`,
`sh_mem_config`, `sh_mem_bases` at vmid 0 and 1).

**Phase 2 — the register bible.** One file per block under
`bc250/reference/linux-ground-truth/`: register name → BAR5 dword offset → live
value → the kernel source line that programs it (`kernel_refs/gfx_v10_0.c`,
`kfd_gfx_v10.c`, `gc_10_1_0_offset.h`) → one line on what it means. Include the
exact umr commands used so the capture is reproducible.

**Phase 3 — the bring-up sequence.** `bc250/reference/bringup-sequence.md`: the
ordered sequence the EFI must execute (use the corrected order above), the value
each register should hold, and which live observation confirms it. Where the
driver deliberately differs from the reference (see `KNOWN_DIFFS` in
`report.py`), say so and why.

**Phase 4 — verify the community findings, marked by evidence class.** Confirm
what is *proven on silicon* versus *reported*: 40 CU = `CC_GC_SHADER_ARRAY_CONFIG`
+ `SPI_PG_ENABLE_STATIC_WGP_MASK` + `RLC_PG_ALWAYS_ON_WGP_MASK`; BAR5 not BAR0;
GC base `0x1260`; firmware versions pfp `0x94`, me `0x63`, ce `0x25`, mec `0x90`,
rlc `0x0d`, sdma `0x34`. `RESEARCH.md` already tags (V) verified / (R) reported —
keep that discipline.

**Phase 5 — record and hand off.** Update `RESEARCH.md` §0c, `PROJECT_STATUS.md`,
refresh `NEXT_STEPS.md` with one paragraph for the main session: what is
confirmed, what is missing, what the harness should validate next.

## Safety rules (absolute)

- **Read-only on hardware.** No reboots, no power cycles, no voltage/clocks/BIOS
  changes, no `BootOrder`/`LoaderEntryDefault`/`default_entry` edits, no writes to
  `/boot`, no EFI image boots. The main session owns hardware cycles.
- Never load `fw_load_type=0` (direct RLC ucode) — it stalls in the first 1024
  dwords of `RLC_GPM_UCODE_DATA` and wedges the board.
- If the board becomes unreachable (`No route to host`), stop immediately and
  document what you have.
- Board: `ssh bc250@192.168.50.222`. ESP is `/boot` (`/boot/efi` is a stale
  directory inside it — never use it). Root commands:
  `sudo -S -p '' <cmd> < /home/dan/.t3/userdata/secrets/files/f7c3ada47f015b6513befd4235d6db6e`

## Reporting

Commit after each phase with a `bc250:` prefix and push to `origin`
(branch `bc250-gfx1013`). Report findings back concisely at the end of each
phase.

## Definition of done

1. `bc250/reference/linux-ground-truth/` covers all blocks above, from the live
   board, reproducible.
2. `bc250/reference/bringup-sequence.md` matches the real sequence (no
   `LOAD_TOC`, no `AUTOLOAD_RLC`) and cites the live value behind each step.
3. `tests/reg_offsets.py` checks every define in `amd_regs.inc`, 0 mismatches.
4. `RESEARCH.md` §0c and `PROJECT_STATUS.md` updated; `NEXT_STEPS.md` refreshed.
5. Everything committed and pushed; the board is untouched and still on Linux.
