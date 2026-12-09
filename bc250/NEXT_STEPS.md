# NEXT STEPS — BC-250 bare-metal port (written 2026-12-10, overnight session)

## Where the tree stands

Branch `bc250-gfx1013`, up to date with upstream `6d37993`. Host tests all green
(`make -C 00-engine/baremetal amd-tests`, `tests/reg_offsets.py` 59 defines,
`kernels/gfx1013 make verify` 5 kernels). Current image: build it, don't trust a
hash from this file.

**Proved on silicon:** the bring-up completes (`\LLMBOOT.DAT` = `0xf000`), the RLC
runs loaded microcode (`RLC_CNTL[0]=1`, `RLC_GPM_STAT[22]=0`), and the PSP GPCOM
path works end to end.

**Where it stops:** the M2 gate (one AQL kernel dispatched, result read back). It
fails with a completion timeout, and the decisive evidence was that the **MEC
register block does not answer** — reading `CP_HQD_*` with ME 1 selected hung the
bus while ME 0 reads returned 0. The MEC has no microcode, because PSP mode
skipped stages 6-8: that is only safe in amdgpu because its RLC autoload moves the
CP images into place, and `AUTOLOAD_RLC` never runs on this part
(`autoload_supported = false`). **Stages 6-8 now run in both modes.**

## Do this next, in order

1. **Run one hardware cycle** with the current image (build it first). It tests
   two independent fixes at once that are both plausible unblocks:
   - stages 6-8 now load the PFP/CE/MEC microcode ourselves;
   - `GCVM_CONTEXT0_PAGE_TABLE_BASE_ADDR_LO32` now carries the PTE `VALID` bit
     (the live reference is `0x6fe00001`; we wrote the bare aligned address).
   Expect either `0x8f9` + payload `0x324D403035324342` (M2 met) or a failure code
   in `\LLMFAIL.DAT` with `\LLMR6.DAT` (queue registers) and `\LLMR7.DAT` (CP
   state right after the ucode load). The watchdog is armed around both the
   bring-up and the M2 gate, so a hang should self-reset in ~90 s.

2. **If the MEC answers but the completion signal never fires, the next suspect is
   the submit mechanism.** `amd_aql_submit` writes `CP_HQD_PQ_WPTR_LO`, i.e. a
   doorbell-less submit. That is our own construction and nothing in amdgpu does
   it: KFD rings a *doorbell*, and the kernel's KIQ writes `CP_RB0_WPTR`. The live
   reference queue has `CP_HQD_PQ_DOORBELL_CONTROL = 0xe0000018` (DOORBELL_EN=1,
   DOORBELL_OFFSET=6) whereas our MQD writes 0, and KFD's `hqd_load` forces
   DOORBELL_EN on before triggering the wptr poll. Implementing the doorbell means
   mapping BAR2 (2 MiB at `0xd0000000`), choosing an index, setting
   `DOORBELL_OFFSET` in the MQD, and writing the wptr there instead of the
   register. That is the most likely remaining blocker after the MEC.

3. **Get an AQL reference queue** to settle the AQL-specific `CP_HQD_PQ_CONTROL`
   fields (SLOT_BASED_WPTR, NO_UPDATE_RPTR, QUEUE_FULL_EN) and the doorbell offset
   encoding. KFD user queues are always AQL format, but nothing creates one on
   this board by itself: `vulkaninfo` works (RADV GFX1013) yet leaves no KFD
   client, and there are **no Vulkan headers installed** (runtime, `vkcube`,
   `glslc` and `vulkaninfo` are). Options: a small Vulkan compute app written
   against hand-declared types + `dlopen`, or a minimal GL/Vulkan dispatch through
   an existing tool. Then `umr -uq kfd` dumps a real AQL queue to diff against.

## The emulation harness (use this first, always)

`bc250/emulation/` compares the driver against the *working* Linux GPU:

```
# on the board (read-only; cannot wedge anything)
sudo python3 bc250/emulation/read_live.py > snapshot.tsv
# anywhere (snapshot committed, so this works offline)
python3 bc250/emulation/report.py
python3 bc250/emulation/report.py --fields CP_HQD_PQ_CONTROL
```

`report.py` parses shifts/masks out of `gc_10_1_0_sh_mask.h`, so no bit table is
hand-transcribed. 16 driver values currently MATCH the reference. Anything that
stops matching is a regression; `KNOWN_DIFFS` lists the deviations we understand.

**The key trick:** `umr --sbank <me> <pipe> <queue> <vmid>` does the same
`GRBM_GFX_CNTL` selection the driver now does (`amd_hqd_select`). Skip it and the
reference reads empty — that mistake cost a full debug cycle.

## Open hardware questions

- **24 vs 40 CU.** The board is fused to 24 (`CC=0xffe00000` after our unlock
  writes, and KFD reports 24). Unresolved; `amd_enable_cus` stays opt-in.
- **Does `CP_HQD_PQ_WPTR_LO` alone wake the MEC?** See step 2.
- **CSB (clear-state buffer) is never programmed.** `RLC_CSIB_*` are 0 and the
  bring-up skips `init_csb`; the RLC runs without it. The real data lives in
  `clearstate_gfx10.h` + `gfx_v10_0_get_csb_buffer` if it turns out to matter.

## Rules that must not be broken

- **One change per cycle.** Host-test before hardware. Read `\LLMBOOT.DAT` first
  after every cycle.
- **Never retry the direct RLC ucode load** (`RLC_GPM_UCODE_DATA`): it stalls in
  the first 1024 dwords and wedges the board.
- **Never** change voltage, clocks, BIOS or firmware BootOrder.
- The ESP is `/boot`; `/boot/efi` is a stale directory inside it — never deploy
  there. Use `/root/bc250-tools/bc250-deploy.sh`.
- Marker map and stage codes: `BRINGUP_RUNBOOK.md`. Cycle tool:
  `/root/bc250-tools/bc250-cycle.sh` (one-shot `LoaderEntryOneShot`, fallback
  pinned to `Linux-no-amdgpu` so a wedged GPU cannot hang the next Linux boot).
