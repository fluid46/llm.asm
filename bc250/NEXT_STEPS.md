# NEXT STEPS — BC-250 bare-metal port (rewritten 2026-12-10, offline research session)

## Where the tree stands

Branch `bc250-gfx1013`. Host tests all green (`make -C 00-engine/baremetal
amd-tests`, `00-engine/baremetal/tests/reg_offsets.py` → **142 register facts, 0
mismatches**, `kernels/gfx1013 make verify`). Build the image, don't trust a hash
from this file.

**Proved on silicon:** the bring-up completes (`\LLMBOOT.DAT` = `0xf000`); the PSP
GPCOM path works end to end (`SETUP_TMR` + ten `LOAD_IP_FW` frames); the RLC runs
loaded microcode (`RLC_CNTL[0]=1`, `RLC_GPM_STAT=0x00b40016`); the CP unhalts
(`CP_STAT=0`); GPUVM maps and attaches; the AQL queue goes **ACTIVE** with our ring
base and our `PQ_CONTROL`; our `CP_HQD_PQ_WPTR_LO` write **lands**.

**Where it stops:** `CP_HQD_PQ_RPTR` stays 0 — the MEC never fetched. That is the
whole M2 gate.

**What changed in this session (offline, no board):** the register bible
(`reference/linux-ground-truth/`, seven block files) and the corrected sequence
(`reference/bringup-sequence.md`) were produced from the kernel source plus the
committed live captures. It re-ranks the suspects and corrects two beliefs:

- **"The MEC has no microcode" is not established.** In PSP mode the kernel
  *deliberately* skips its own CP ucode load because `LOAD_IP_FW` already placed
  the images — so stages 6-8 are our addition, not a fix. What was actually
  observed is "the MEC register block did not answer", which has a second
  explanation: our stages 6-8 point `CP_*_IC_BASE_LO/HI` at a GPU VA **before**
  GPUVM context 0 is enabled (amdgpu brings GMC up first, we do it after).
- **The submit is a stronger suspect, in source.** `gfx_v10_0_ring_set_wptr_compute()`
  writes a doorbell, and without one prints `"requires doorbell!"` and writes
  *nothing* — there is no MMIO wptr path for a MEC ring (the `CP_RB0_WPTR`
  fallback is GFX-only). The old note here ("the kernel's KIQ writes
  `CP_RB0_WPTR`") was wrong: the KIQ uses a doorbell too.

## Do this next, in order

0. **Free, no hardware cycle:** when the board answers, run the capture that could
   not be taken today. It is read-only, cannot wedge anything, and fills the 14
   gaps in `emulation/PENDING-CAPTURE.txt`:

   ```
   sudo python3 bc250/emulation/read_live.py > bc250/emulation/live-YYYY-MM-DD.tsv
   python3 bc250/emulation/report.py          # then commit the tsv
   ```

   Priority inside that set: `CP_PQ_WPTR_POLL_CNTL` / `_CNTL1` / `CP_PQ_STATUS` /
   `CP_MEC_DOORBELL_RANGE_*` — they decide whether step 2 below is even needed.

1. **One cycle: the wptr poller** (`CP_PQ_WPTR_POLL_CNTL.EN`, `POLL_ACTIVE` as the
   observation). This is the doorbell-free way to wake a MEC queue: point
   `CP_HQD_PQ_WPTR_POLL_ADDR` at our wptr word (already in the MQD), write
   `CP_PQ_WPTR_POLL_CNTL1 = 1 << (pipe * num_queue_per_pipe + queue)`, then
   `CP_PQ_WPTR_POLL_CNTL = EN | PERIOD`. A submit becomes a memory write + `sfence`.
   No BAR2 mapping, no new address space, one code path.
   Expect: `POLL_ACTIVE=1` on readback, then `CP_HQD_PQ_RPTR` advancing, then the
   completion signal and marker `0x8f9` + `0x324D403035324342`.

   **In the tree, not yet deployed (image `fea0041f`).** Writing this exposed the
   actual gap: `kgd_hqd_load` only touches the per-queue *mask* (our `_CNTL1`
   write), but the poller has to be enabled globally first —
   `CP_PQ_WPTR_POLL_CNTL.EN` (bit 31) with a period in `[7:0]`. We had never
   written that register at all, so the mask armed a poller that was switched
   off. It is now written before the mask, and both `CP_PQ_WPTR_POLL_CNTL`
   (`EN`, `POLL_ACTIVE`) and `CP_PQ_STATUS` (`DOORBELL_*`) are in the register
   dump, so the cycle reports whether the poller took instead of leaving it to
   inference.

2. ~~**If RPTR still never moves: `RPTR_BLOCK_SIZE = 9`.**~~ **Withdrawn — that
   would have been a regression.** The 5-vs-9 difference is two different queue
   types, not a stale constant:
   - `kfd_mqd_v10.c:166` (user AQL queue): `5 << RPTR_BLOCK_SIZE_SHIFT`
   - `gfx_v10_0.c:6991` (kernel PM4 ring): `order_base_2(page/4)-1 = 9`
   We build a user AQL queue, so **5 is correct**; `CP_HQD_PQ_CONTROL = 0x08084509`
   is what both KFD's formula and live silicon produce. `tests/amd_driver_smoke.asm`
   now asserts that exact value plus `IB_CONTROL` and `EOP_CONTROL`, so it cannot
   drift. Nothing to change here — this check removed a suspect instead of
   spending a cycle on it.

3. **A real doorbell — now the primary route, not the fallback.** Evidence from
   `kfd_gfx_v10.c` and `gfx_v10_0.c`: every KFD user queue is created with a
   doorbell (`init_mqd` always writes `DOORBELL_OFFSET`), and
   `gfx_v10_0_ring_set_wptr_compute` writes a doorbell or writes *nothing*.
   Decisive detail: **nothing in the whole GFX driver ever sets
   `CP_PQ_WPTR_POLL_CNTL.EN = 1`** — the only access is `hqd_destroy` clearing it
   (gfx_v10_0.c:7053) — yet KFD arms `CNTL1`/`POLL_ADDR` and expects the poller to
   be running. So either that bit resets enabled on this part or the CP firmware
   sets it; the driver never says. Setting it ourselves is an invention, so it is
   now opt-in (`\LLMPOLLER`) and the doorbell path is primary.
   Map BAR2 (2 MiB at `0xd0000000`), set
   `DOORBELL_OFFSET` in the MQD, `CP_MEC_DOORBELL_RANGE_LOWER/UPPER`
   (`0x0305c`/`0x0305d`, in **bytes**: `index*2 << 2`), `CP_PQ_STATUS.DOORBELL_ENABLE=1`,
   then write the wptr to the doorbell page. `kgd_hqd_load` also forces
   `DOORBELL_EN=1` in `CP_HQD_PQ_DOORBELL_CONTROL` before arming anything — our MQD
   leaves it 0.

4. **Separately, a one-cycle question worth asking early:** with GPUVM now known to
   belong *before* the CP ucode load, run the current image with **stages 6-8
   disabled**. If the MEC answers and the queue loads, the PSP's load was
   sufficient, stages 6-8 were a red herring, and the "MEC has no microcode"
   theory dies. If it fails differently, that is information too.

   **This is now the default**: stages 6-8 run only when `\LLMCPUCODE` exists in
   the ESP root, which matches the kernel (it skips them in PSP mode). No rebuild
   is needed either way — just create or delete the file.

   **Trap:** turning the flag on does *not* fix the ordering. Stages 6-8 still run
   before stage 11, so they still point `CP_*_IC_BASE_LO/HI` at a VA that GPUVM
   context 0 cannot translate yet. If the flag turns out to be necessary, the
   stages have to be *moved* after the GPUVM attach, not merely enabled — the
   kernel's IP order is gmc→gfx for this reason.

5. **Get an AQL reference queue** to settle the AQL-only `CP_HQD_PQ_CONTROL` fields
   (SLOT_BASED_WPTR, NO_UPDATE_RPTR, QUEUE_FULL_EN) and the doorbell offset
   encoding. KFD user queues are always AQL, and nothing creates one here by
   itself: `vulkaninfo` works (RADV GFX1013) but leaves no KFD client, and there are
   **no Vulkan headers installed** (runtime, `vkcube`, `glslc`, `vulkaninfo` are).
   A small Vulkan compute app against hand-declared types + `dlopen` would do it;
   then `umr -uq kfd` dumps a real AQL queue.

## The emulation harness (use this first, always)

`bc250/emulation/` compares the driver against the *working* Linux GPU. It now
merges both committed captures — the 2026-12-08 postinit dump (PSP, RLC/CSB, THM)
and the 2026-12-10 per-queue umr dump (the whole HQD window):

```
# on the board (read-only)
sudo python3 bc250/emulation/read_live.py > snapshot.tsv
# anywhere (both snapshots are committed, so this works offline)
python3 bc250/emulation/report.py
python3 bc250/emulation/report.py --fields CP_HQD_PQ_CONTROL
python3 bc250/emulation/report.py --check-hqd-map      # capture list vs header
```

`report.py` parses shifts/masks out of `gc_10_1_0_sh_mask.h` (no hand-transcribed
bit table). **19 driver values MATCH the reference**; a drop is a regression.
`KNOWN_DIFFS` lists every deviation we understand, with the reason.
`--check-hqd-map` proves the 55 captured HQD names cover the 56-dword window with
its one reserved hole — that is the "4-byte shift" class of bug, and the capture is
the thing it would otherwise silently corrupt.

**The key trick:** `umr --sbank <me> <pipe> <queue> <vmid>` does the same
`GRBM_GFX_CNTL` write the driver's `amd_hqd_select` does. Skip it and the reference
reads empty — that mistake cost a full debug cycle.

## Feature flags on the ESP (no rebuild needed to try any of these)

Created as files in the ESP root, read at boot. All default **off**, so the image
is conservative unless a cycle asks for more. This is what makes one-variable-per-
cycle possible without reflashing.

| file | what it adds | evidence behind it |
|---|---|---|
| `\LLMM2` | run the M2 gate (one AQL kernel + readback) | opt-in since the start |
| `\LLMPSP` | load the RLC through the PSP | verified: bring-up reaches `0xf000` |
| `\LLMCPUCODE` | stream CP/MEC microcode (stages 6-8) | **not** the kernel's PSP-mode behaviour; exists to settle the question |
| `\LLMPOLLER` | set `CP_PQ_WPTR_POLL_CNTL.EN` | amdgpu never sets this bit — an experiment |
| `\LLMDOORBELL` | submit through BAR2 (the supported path) | `set_wptr_compute` requires it |
| `\LLMDEQUEUE` | dequeue the selected queue from the MEC (`CP_HQD_DEQUEUE_REQUEST=1`, poll `CP_HQD_ACTIVE=0`) before `amd_hqd_load` | amdgpu-wddm M44/M58: MEC retains fetch state across a halt |
| `\LLMSLOT` | which ME/pipe/queue/vmid the queue loads onto: default `1/0/0/0`, with the file `1/0/1/0` | avoid the slot Linux's KFD queues last programmed |
| `\LLMTCO` | arm the watchdog 60 s, record its registers, disarm | verifies our own arming, zero risk |
| `\LLMDUMP` | allow the per-queue HQD dump after an M2 failure (**wedges this board**; opt-in only) | measured twice at marker `0x8fa` |
| `\LLMSCHED` | enable the RLC scheduler slot for our queue (`RLC_CP_SCHEDULERS` bit 7) | measured: ours `0x58504840` vs live `0x5850c0c8` — same map, enable bits clear |
| `\LLMWPTRSYNC` | reconcile `CP_HQD_PQ_WPTR_LO/HI` with the queue's current `CP_HQD_PQ_RPTR` before activation | `kgd_hqd_load`: "WPTR==RPTR before starting the poll" |
| `\LLMQOS` | add the six QOS/switch bits the working queue has (incl. `PQ_SWITCH_QOS_EN`) | measured delta: our `0x00005301` vs live `0x0be05301` |
| `\LLMDEQUEUE` | dequeue from the MEC before loading (clear stale fetch state) | amdgpu-wddm M44/M58 |
| `\LLMSLOT` | use ME1/pipe0/**queue1** instead of queue0 (the slot Linux last programmed) | fact M40 |
| `\LLMPROBE` | diagnostic-only: snapshot the firmware's GPU state to `LLMR8.DAT` and exit, no bring-up | a cycle that provably cannot wedge (global reads only) |
| `\LLMTCOHOLD` | arm the TCO 180 s and leave it armed through the chainload | **measured: does not survive POST, so it cannot protect a boot.** Kept for the record |
| `\LLMDIAG` | diagnostic-only cycle: stop after the register dumps | bisect, no ucode load |
| `\LLMSTOP10` | stop after CP enable | bisect, one stage per cycle |
| `\LLMSTOP11` | stop after the GPUVM attach | as above |
| `\LLMSTOP12` | stop after the AQL queue load | as above |

## Open hardware questions

- **24 vs 40 CU.** Mechanism known: the board is fused to 24 (`CC=0xfff80000`
  cold), stock amdgpu enumerates from that fuse (hence KFD's 24), and the community
  patch *clears* the fuse to get 40. One anomaly open: a Linux boot reads
  `CC=0xffe00000` although nothing in stock amdgpu writes it — the writer is
  unidentified, so don't trust that value as a reference. Dispatch at 40 CU is
  unmeasured; `amd_enable_cus` stays opt-in.
- **Does `CP_HQD_PQ_WPTR_LO` alone wake the MEC?** Step 1/3 answer it; the source
  says no.
- **CSB (clear-state buffer) is never programmed.** `RLC_CSIB_*` are 0 and the
  bring-up skips `init_csb`; the RLC runs without it. Data lives in
  `clearstate_gfx10.h` + `gfx_v10_0_get_csb_buffer` if it turns out to matter.
- **HQD address fields do not read back** (`CP_MQD_BASE_ADDR == _HI == 0xf4` on a
  live queue). Never validate a queue load from the base registers; use `ACTIVE`,
  `PQ_CONTROL`, `WPTR_LO`, `RPTR`, `CP_HQD_ERROR`.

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
- No `LOAD_TOC`, no `AUTOLOAD_RLC` — both are unreachable on this part and one was
  rejected on silicon. `reference/linux-ground-truth/psp.md`.
