# M2 gate: why the queue never fetches — plan for the next hardware session

Written 2026-12-10 after six cycles. Format follows
`plans/2026-12-09-board-cycle-plan.md`: evidence tags per claim, gaps ranked by what
blocks the gate, then cycles with a decision tree.

**[V]** measured on this board or read from the kernel source · **[H]** host-verified
· **[?]** unverified.

---

## 0. Where the port actually is

| stage | state |
|---|---|
| bring-up 0-12 | **[V]** completes, `\LLMBOOT.DAT = 0xf000`, ~50 s |
| PSP / RLC / CP | **[V]** `RLC_CNTL=1`, `RLC_GPM_STAT=0x00b40016`, `CP_STAT=0`, `CP_MEC_CNTL=0` |
| GPUVM map + attach | **[V]** `GCVM_CONTEXT0_CNTL=0x007ffe01`, PT base with VALID bit |
| AQL queue load | **[V]** `CP_HQD_ACTIVE=1`, `PQ_CONTROL=0x08084509`, `PQ_BASE` = our ring, `PQ_WPTR_LO=1`, `CP_HQD_ERROR=0` |
| **CP fetch** | **[V] never happens**: `CP_HQD_PQ_RPTR=0` and the rptr word the CP writes into our memory stays 0 (`\LLMR7.DAT` `0xF0004`). *(An earlier draft also cited `DOORBELL_UPDATED=0` as evidence the doorbell never arrived — that was wrong, see §1.)* |
| M2 gate | **[?]** blocked on the fetch |

## 1. Closed, by measurement (do not reopen)

| claim | status |
|---|---|
| "`DOORBELL_UPDATED=0` proves the CP never saw the doorbell" | **[V] WITHDRAWN, bad inference.** The bit only latches when `DOORBELL_UPDATED_EN` (bit 2) is set, and the *working* GPU reads `CP_PQ_STATUS = 0x2` as well — `UPDATED=0`, `UPDATED_EN=0`. So the bit means nothing on either machine. Whether our doorbell reached the CP is **unknown**, and needs `DOORBELL_UPDATED_EN=1` set before ringing to be observable at all |
| "the doorbell byte offset is computed wrong" | **[V] no.** `compute_ring_init` sets `doorbell_index = (mec_ring0 + id) << 1` (slot → 32-bit units), and the MQD field is that value shifted by `DOORBELL_OFFSET_SHIFT=2`, so raw = slot×8 = the BAR2 byte offset. Live KIQ: index 6 → raw `0x18` = byte 24 = slot 3. Ours: slot 1 → raw 8, BAR2+8. Consistent |
| "the MEC needs its own HPD/EOP buffer or queues never run" | **[?] dissolved.** `gfx_v10_0_mec_init` allocates one EOP buffer and hands each ring a *slice* of it (`hpd_eop_gpu_addr + ring_id * GFX10_MEC_HPD_SIZE`); the queue uses the address in its own MQD, which is why `amdgpu_ring_init_mqd` takes `eop_gpu_addr` per ring. Any GPU-visible buffer works. Our 2 KiB ring matches `GFX10_MEC_HPD_SIZE` |

| hypothesis | how it died |
|---|---|
| CP wptr poller wakes the queue | **[V]** on the working GPU `CP_PQ_WPTR_POLL_CNTL = 0` (`EN=0`, `POLL_ACTIVE=0`) and `_CNTL1 = 0`. Nothing uses it |
| the submit just needs a real doorbell | **[V]** the doorbell path ran: `DOORBELL_CONTROL=0x4000000a`, `CP_PQ_STATUS=2`, `BAR2=0xd0000000` (lspci agrees), `CP_HQD_ERROR=0` — still no fetch, and no doorbell update registered |
| the MEC needs `MAP_QUEUES` / a KIQ first | **[V] withdrawn.** `gfx_v10_0_kiq_init_queue()` (gfx_v10_0.c:7151) brings up amdgpu's own MEC queue with `amdgpu_ring_init_mqd` + `kiq_init_register`, i.e. direct HQD writes, and never maps it. `MAP_QUEUES` is the KFD user-queue/HWS path, optional for us |
| `RPTR_BLOCK_SIZE` should be 9 | **[V] no.** 9 is `gfx_v10_0.c`'s PM4-ring formula; `kfd_mqd_v10.c:166` uses 5 for AQL, which is what we build |

## 2. Open candidates, ranked by (probability × cheapness to settle)

Each is a way a queue that is *described* fails to be *scheduled*.

1. **`RLC_CP_SCHEDULERS` is never written.** **[V] decision (workqueue item 2):** we
   cannot choose its value offline, and should not guess. What is known: the register
   holds four scheduler slots; the working GPU enables slot0 = me2/pipe1/q0 and slot1 =
   me2/pipe0/q0, both on me=2; our queue loads at ME1/pipe0/{queue0 default, queue1
   with `\LLMSLOT`}. Whether our ME numbering corresponds to the RLC's me=2 is exactly
   the unresolved question (umr's `--sbank` base vs `ring->me = mec+1`), and guessing it
   would be the same mistake as the double-counted GC base.
   **What settles it is already in the build:** `RLC_CP_SCHEDULERS` was added to the
   register dump, so the next cycle reads *our* image's value after bring-up. If it is
   zero, the RLC was never told about any queue and writing a slot is justified; if it
   is non-zero, the firmware already programmed it and this candidate dies. That
   observation costs nothing and must precede any `\LLMSCHED` write.

   Original note: **[V] measured on the working GPU:
   `0x5850c0c8`** — enable(bit 7) | me=2 | pipe=1 | queue=0, exactly the encoding
   `kiq_setting()` writes. Not zero, and never touched by us. Promoted to the top
   candidate. **[V]** `gfx_v10_0_kiq_setting()`
   writes it: `(me<<5)|(pipe<<3)|queue`, with `|0x80` to enable, "tell RLC which is
   KIQ queue". We have never touched this register. Whether a non-KIQ queue needs
   its own slot is the question. **Cost: source reading, then one cycle.**
2. **We strobe `CP_HQD_EOP_RPTR.INIT_FETCHER`; the kernel-queue path does not.**
   **[V]** `kiq_init_register` omits it; `kgd_hqd_load` (KFD user queue) has it. We
   borrowed the KFD form. If the kernel form is right for us, the strobe is not
   harmless. **Cost: one cycle, ideally combined with 2.**
3. **Our MQD was validated against the wrong builder.** **[V]** checked against
   `kfd_mqd_v10.c` (KFD user queue), never against `amdgpu_ring_init_mqd` (kernel
   compute queue — the closest working analogue). PM4/AQL differences are
   legitimate; any others are bugs. **Cost: source reading, zero cycles.**
4. **MEC queue slot not allocated / wrong slot.** **[?]** `CP_MAX_CONTEXT=7` was read, but
   nothing verifies that ME1/pipe0/queue0 is a slot the MEC will schedule, as
   opposed to one we merely programmed. **Cost: needs a live AQL queue to compare
   (see 3.2).**
5. **Doorbell index.** **[V]** the working queue uses index 3 (field 6, byte 24);
   we chose 1. Both are inside the MEC range, so this is unlikely to matter —
   listed for completeness, cheap to match. (The *arithmetic* is verified
   correct — see §1 — so this is only about which slot we pick.)

6. **MEC fetch state survives the halt on our slot — dequeue-before-load.** **[V]**
   amdgpu-wddm M44/M58: the MEC keeps a queue's fetch state outside the
   `CP_HQD_*` registers across a halt (measured: a UTCL2 VMID 0 fault at the
   first bring-up's ring address after a second bring-up at a new address).
   Our default slot ME1/pipe0/queue0 is exactly the one Linux's KFD queues last
   programmed (fact M40), so a warm boot finds the MEC still walking the old
   ring: `CP_HQD_ACTIVE=1`, `CP_HQD_PQ_RPTR=0`, never fetches — our exact
   symptom. Fix: dequeue the queue while the MEC still runs, immediately before
   `amd_hqd_load`, under the same GRBM selection the load uses
   (`amd_hqd_dequeue`: `CP_HQD_DEQUEUE_REQUEST = 1` (DRAIN_PIPE), bounded poll
   of `CP_HQD_ACTIVE[0]`, then `CP_HQD_DEQUEUE_REQUEST = 0`; returns 1 if it
   went inactive, 0 on timeout). Source: `D-Ogi/amdgpu-wddm`
   `driver/shim/bc250_gfx.c` `bc250_kiq_dequeue()`; the handshake itself is
   upstream's from `kgd_hqd_destroy` (gfx_v10_0.c area :606-619) and
   `gfx_v10_0_kiq_init_register()`'s active branch (:7031-7041). Full sequence
   and citations: `bc250/reference/mec-dequeue.md`.
   **Status: implemented and host-tested** (`tests/amd_driver_smoke.asm`,
   `test_hqd_dequeue`: write precedes the HQD block write; ACTIVE is polled with
   a bound; a never-inactive queue returns 0 without hanging; the request
   register is restored). Gated behind the `\LLMDEQUEUE` ESP flag so a cycle can
   enable/disable it without a rebuild. Zero cycles spent; one cycle observes
   it on silicon.

**New, and now the cheapest useful observation:** set `CP_PQ_STATUS.DOORBELL_UPDATED_EN`
(bit 2) before ringing, then read `DOORBELL_UPDATED` (bit 0). That turns "did the
doorbell reach the CP" from unfounded inference into a measurement, and it is a
two-register change.

## 3. How to settle them, cheapest first

### 3.1 Source diff against the closest working example — **[?] → zero cycles**

`gfx_v10_0_kiq_init_queue` / `amdgpu_ring_init_mqd` / `gfx_v10_0_mec_init` are the
working analogues of what we do. Diff field by field against `amd_aql.asm` and
`amd_hqd_load`. This technique found every real bug in this port so far; candidates
1, 2 and 4 are all answerable this way, and candidate 1 in particular would explain
the symptom completely.

Deliverable: a table "our value / kernel value / why it differs", committed, plus
whichever changes are justified.

### 3.2 A live AQL queue as the oracle — **needs a normal Linux boot, zero GPU cycles**

`bc250/tools/kfd_aql_probe.c` (written, compile-clean) creates a real AQL queue
through `/dev/kfd` and holds it while `umr --sbank` reads the HQD. That is a queue
that *works*, on this exact silicon, in the same AQL mode we use — the strongest
evidence obtainable, and it needs no EFI boot.

Blocked only by the board being on `Linux-no-amdgpu` (`/dev/kfd` absent).

**The risk, stated plainly:** the GPU has not been probed by amdgpu since our image
last ran on it, and the cmdline carries `nowatchdog`, so a hang during amdgpu's
probe is a power cycle. That is precisely the failure the safe default exists to
prevent, so it must not be walked into casually.

**Mitigation attempted, and it DOES NOT WORK — measured 2026-12-10.**

`\LLMTCOHOLD` was implemented and run: the image armed the FCH TCO for 180 s and
left it armed across the chainload, doing no GPU work (marker `0xE0D`, image
`8e938dda`). The deadline passed and **the board never reset**; boot time was
unchanged. The firmware reinitialises the FCH TCO during POST, so an armed timer
cannot be carried across a reboot. It therefore cannot protect a Linux boot whose
amdgpu probe hangs.

Consequences:
- The "bounded risk" claim in the earlier draft of this plan is withdrawn. A normal
  boot on a GPU our image last touched carries a real, unmitigated power-cycle risk.
- Nothing software-side fixes it: the hang is in amdgpu's probe, before systemd, so
  no watchdog service is running yet.
- The guard now loads `sp5100_tco` and magic-closes `/dev/watchdog` anyway, in case a
  timer ever does survive, and the `0xE0D` marker now distinguishes "failed to arm"
  from "armed but did not survive".

**So the oracle requires a supervised boot** — someone able to power-cycle the
board. It is not something to start unattended, and it is deferred until that is
agreed.

### 3.3 Then one guided cycle

Only after 3.1 and 3.2. The changes justified by them, not a guess.

## 4. What this plan does *not* do

- No KIQ. Withdrawn in §1.
- No more poller writes.
- No more MQD value tuning by inference: the MQD matches `kfd_mqd_v10.c` field for
  field, and the remaining difference will come from the source diff or the live
  oracle, not from reasoning.
- No 40 CU / CSB / MEC2 work. All post-M2.

## 5. Cycle definition and decision tree (for 3.3, when we get there)

| | |
|---|---|
| change | only what 3.1/3.2 justify |
| ESP | `\LLMM2 \LLMPSP \LLMCPUCODE` + whatever the change needs |
| expect (success) | `\LLMBOOT.DAT = 0x8f9` with payload `0x324D403035324342`; `\LLMFAIL.DAT` absent |
| expect (likely) | `0x0c` again, with `\LLMR7.DAT` `0xF0004` telling us whether the CP touched the ring |

Decision tree:
- `RPTR` moves, `CP_HQD_ERROR=0`, completion signal set → M2 met, go to rung 2 (one
  real kernel vs a CPU reference, `k_gemv_q8_0`).
- `RPTR` moves, no completion → the queue is scheduled; the packet or the
  completion address is wrong. Check `CP_HQD_ERROR`, then the AQL header.
- `CP_HQD_ERROR != 0` → the CP is reporting a queue fault; decode it before
  anything else. This is the first cycle in which that register can speak.
- nothing changes at all → the queue is still not scheduled; go back to 3.1 with
  the *other* candidates, in particular `RLC_CP_SCHEDULERS`.
- wedge in `hqd_load` → the per-step markers `0x8e7`-`0x8ea` name the write.

## 6. Order of work

1. **3.1 source diff** (no hardware). Candidates 1, 2, 4.
2. **3.2 setup**: `\LLMTCOHOLD` + guard disarm. One image build, host-tested.
3. **3.2 oracle**: boot normal Linux **supervised** (TCO-hold does not work — see
   §3.2), run the KFD probe, capture the live AQL queue. Then `safe-default` back on.
4. **3.3 one cycle** with the justified change.

Steps 1 and 2 are safe and offline. Step 3 carries an *unmitigated* amdgpu-probe
risk and needs a human who can power-cycle the board.
