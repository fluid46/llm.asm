# The submit path: what the kernel actually does

Written 2026-12-10, offline, after the board went down. Every claim below is a
source citation, not an inference. It exists because three cycles were spent
reconstructing this from fragments, and one of those cycles wedged the board.

The question it answers: **how does a MEC queue's write pointer actually reach the
CP on gfx10?** Everything else in the bring-up is verified against the kernel; this
is the part that was not.

## Answer

There are exactly two mechanisms, and the driver only ever uses the first.

1. **A doorbell write.** `gfx_v10_0_ring_set_wptr_compute()` (gfx_v10_0.c:8612):

   ```c
   if (ring->use_doorbell) {
           atomic64_set((atomic64_t *)ring->wptr_cpu_addr, ring->wptr);
           WDOORBELL64(ring->doorbell_index, ring->wptr);
   } else {
           dev_warn_once(adev->dev, "%s requires doorbell!\n", __func__);
   }
   ```

   With no doorbell it writes **nothing** — no MMIO fallback exists for a MEC
   queue (the `CP_RB0_WPTR` fallback is GFX-ring only). So a bare
   `CP_HQD_PQ_WPTR_LO` write is not a supported submit, which is what our driver
   currently does.

2. **The CP write-pointer poller**, for queues with no doorbell. `kgd_hqd_load()`
   (kfd_gfx_v10.c:240-283) arms it whenever `wptr != NULL`, which for KFD user
   queues is always:

   ```c
   WREG32(CP_HQD_PQ_WPTR_POLL_ADDR,    lower_32_bits((uint64_t)wptr));
   WREG32(CP_HQD_PQ_WPTR_POLL_ADDR_HI, upper_32_bits((uint64_t)wptr));
   WREG32(CP_PQ_WPTR_POLL_CNTL1, get_queue_mask(adev, pipe_id, queue_id));
   ```

   Note what is *absent*: `CP_PQ_WPTR_POLL_CNTL.EN` is never written here, and
   across the whole GFX driver the only access to that register is
   `WREG32_FIELD15(GC, 0, CP_PQ_WPTR_POLL_CNTL, EN, 0)` in `kgd_hqd_destroy`
   (gfx_v10_0.c:7053). So KFD arms a mask and an address and expects the poller to
   already be running — either the field resets enabled on this part, or the CP
   firmware sets it. **The driver never says, so we do not know.**

   That matters because our driver writes `EN | PERIOD` there. It is an invented
   value for a control register the reference never writes, and it went in during
   the same cycle as two other untested writes. It is now behind `\LLMPOLLER`
   (default off).

## What the doorbell path needs

All of it is now precedent-backed:

| step | value | source |
|---|---|---|
| map BAR2 | PCI BAR index 2 | every queue that submits via doorbell |
| `DOORBELL_OFFSET` in the MQD | field value `index*2`, shift 2, so the bits are `index*8` | `__DOORBELL_OFFSET__SHIFT = 2`, mask `0x0ffffffc`. Live KIQ reads `0xe0000018`: field 6, `6<<2 = 24 B` = index 3. Note the two unit conventions cancel — `index*2` dwords shifted by 2 is the same number as `index*8` bytes — which is why the raw constant is unambiguous |
| `DOORBELL_EN` | 1 | `kgd_hqd_load` forces it before arming the poller |
| `DOORBELL_BIF_DROP` | 1 for AQL | kfd_mqd_v10.c:210 — set only in the AQL branch |
| `CP_MEC_DOORBELL_RANGE_LOWER` | `(kiq * 2) << 2` | gfx_v10_0.c:7125 — **bytes** |
| `CP_MEC_DOORBELL_RANGE_UPPER` | `(userqueue_end * 2) << 2` | gfx_v10_0.c:7127 — bytes |
| submit | write wptr to memory, then `WDOORBELL64(index, wptr)` | `set_wptr_compute` |

`CP_PQ_STATUS.DOORBELL_ENABLE = 1` is set by the **KIQ** path only
(gfx_v10_0.c:7146), *after* `CP_HQD_ACTIVE`, and only when the ring uses a
doorbell. KFD's `kgd_hqd_load` does not touch it. So it is not obviously required
for a user queue — do not set it without reason.

`WDOORBELL64` writes 8 bytes at `BAR2 + index*8`, and the value written must equal
the wptr word in memory (the `atomic64_set` immediately above it).

Status in the tree (2026-12-10): implemented behind `\LLMDOORBELL`, default off.
`tests/amd_driver_smoke.asm:test_doorbell` asserts the MQD field (`0x0a` for index
1: offset 8 | BIF_DROP), the MEC range (8 and 16 bytes), the 8-byte doorbell write
carrying the packet count with a zero upper half, and that nothing is written when
the doorbell is off.

## Consequences for our driver

* `BAR2` was never captured — `amd_probe.inc` saved BAR0/BAR1/BAR3/BAR5 and
  skipped index 2. Now recorded (`gpu_bar2`), not yet used.
* Our MQD leaves `DOORBELL_OFFSET` at 0 and (before this pass) `DOORBELL_EN` at 0.
  With `EN=1` forced and offset 0, our queue points the doorbell at index 0, which
  belongs to whichever queue owns it. Nobody writes it, so this is probably inert —
  but it is not the reference configuration.
* The poller route remains viable and is the only one that needs no BAR2. It is
  now the *experiment*, not the default: `\LLMPOLLER` sets `EN`, and the per-queue
  mask plus `POLL_ADDR` are written either way, exactly as `kgd_hqd_load` does.

## Order of experiments when the board returns

One variable per cycle, using the per-step markers already in `hqd_load`
(`0x8e7` doorbell, `0x8e8` poller, `0x8e9` EOP fetcher, `0x8ea` `ACTIVE`):

1. Baseline: current image, `\LLMPOLLER` **off**, stages 6-8 off. If the MEC
   answers and `RPTR` moves, everything invented tonight was unnecessary.
2. `\LLMPOLLER` on. Does `POLL_ACTIVE` (bit 30) read back set? That is the direct
   observation of whether the poller took, and it needs no inference.
3. Doorbell: `BAR2 + DOORBELL_OFFSET` path with the range registers.

The primitive-first rule applies: at each step, read `\LLMBOOT.DAT` and the
register dump before deciding anything.


---

# The doorbell was not enough: the MEC needs MAP_QUEUES (2026-12-10, on silicon)

Two cycles were spent on the doorbell hypothesis. The first deployed the doorbell
path and it timed out; the second instrumented it and produced the evidence below.
Both cycles are recorded in `HARDWARE_LOG.md`.

## What the instrumented cycle measured

From `\LLMR7.DAT`, synthetic facts tagged `0xF0000+n`:

| fact | value | meaning |
|---|---|---|
| `0xF0000` BAR2 | `0xd0000000` | the probe found the doorbell BAR; `lspci` agrees (2 MiB) |
| `0xF0002` doorbell read back | `0` | ambiguous on its own — doorbell apertures are typically write-only |
| `0xF0003` `CP_PQ_STATUS` after the ring | `0` | `DOORBELL_UPDATED` never set: the CP saw no doorbell update |
| `0xF0004` rptr word in our memory | `0` | the CP never fetched, matching `CP_HQD_PQ_RPTR = 0` |

And the register file was already correct and unchanged: `CP_HQD_ACTIVE=1`,
`CP_HQD_PQ_DOORBELL_CONTROL=0x4000000a` (EN | offset 8 | BIF_DROP),
`CP_PQ_STATUS=2` at load time (DOORBELL_ENABLE), `CP_HQD_PQ_WPTR_LO=1`,
`CP_HQD_ERROR=0`.

So: the queue descriptor is right, the doorbell is enabled, the write pointer
arrived, the CP reported no error — and it never fetched, and never even registered
a doorbell update.

## Why

`gfx_v10_0_map_queues()` (gfx_v10_0.c:3747) exists precisely to tell the MEC about a
queue, and it is not a register write. It emits a PM4 packet on the **KIQ ring**:

```c
amdgpu_ring_write(kiq_ring, PACKET3(PACKET3_MAP_QUEUES, 5));
amdgpu_ring_write(kiq_ring,
        PACKET3_MAP_QUEUES_QUEUE_SEL(0) | PACKET3_MAP_QUEUES_VMID(0) |
        PACKET3_MAP_QUEUES_QUEUE(ring->queue) | PACKET3_MAP_QUEUES_PIPE(ring->pipe) |
        PACKET3_MAP_QUEUES_ME((ring->me == 1 ? 0 : 1)) |
        PACKET3_MAP_QUEUES_QUEUE_TYPE(0) | PACKET3_MAP_QUEUES_ALLOC_FORMAT(0) |
        PACKET3_MAP_QUEUES_ENGINE_SEL(eng_sel) | PACKET3_MAP_QUEUES_NUM_QUEUES(1));
amdgpu_ring_write(kiq_ring, PACKET3_MAP_QUEUES_DOORBELL_OFFSET(ring->doorbell_index));
amdgpu_ring_write(kiq_ring, lower_32_bits(mqd_addr));
```

The second argument is the **doorbell index** and the third is the MQD address. That
is the association the hardware was missing: an MQD loaded into the HQD register
file makes a queue *described*, not *scheduled*, and a doorbell write is attributed
to a queue only once the MEC has been told that index belongs to it.

This is also why KFD's `kgd_hqd_load` never writes `CP_PQ_WPTR_POLL_CNTL.EN` and why
`set_wptr_compute` can simply write a doorbell: in amdgpu, `map_queues` has already
run. We reproduced the load and skipped the mapping.

## ~~Consequence: the port needs a KIQ~~ — WITHDRAWN, that was wrong

The first version of this section concluded the port needs a KIQ and a
`MAP_QUEUES`. That does not survive reading `gfx_v10_0_kiq_init_queue()`
(gfx_v10_0.c:7151-7185):

```c
gfx_v10_0_kiq_setting(ring);
...
nv_grbm_select(adev, ring->me, ring->pipe, ring->queue, 0);
amdgpu_ring_init_mqd(ring);
gfx_v10_0_kiq_init_register(ring);      // direct HQD register writes
nv_grbm_select(adev, 0, 0, 0, 0);
```

No `MAP_QUEUES` anywhere. amdgpu's own MEC compute queue is brought up exactly the
way ours is — MQD plus direct HQD writes plus a doorbell — and it does not need to
map itself in order to work. `MAP_QUEUES` belongs to the KFD *user queue* path under
hardware scheduling, where the MEC scheduler hands out queue slots; that is optional
here.

So `MAP_QUEUES` is not established as the missing piece, and building a KIQ would be
a large detour that probably fixes nothing. **The cause of `PQ_RPTR = 0` is still
open.**

## What differs between our queue and a working one (next, and cheap)

`gfx_v10_0_kiq_init_queue` is the closest working example to ours — same kind of
queue, same mechanism, no KFD. Diffing it against `amd_hqd_load` is a source task
with no hardware cost, and it is the technique that has found every real bug so far.
Concrete differences already visible:

1. **`gfx_v10_0_kiq_setting()` writes `RLC_CP_SCHEDULERS`** (gfx_v10_0.c:6750):

   ```c
   tmp = RREG32(RLC_CP_SCHEDULERS);
   tmp &= 0xffffff00;
   tmp |= (ring->me << 5) | (ring->pipe << 3) | (ring->queue);
   WREG32(RLC_CP_SCHEDULERS, tmp | 0x80);
   ```

   "Tell RLC which is KIQ queue" — ME/pipe/queue routing plus an enable bit. We
   have never written this register. Whether a non-KIQ queue needs its own slot is
   exactly the question to settle from source.
2. **`amdgpu_ring_init_mqd`** — the MQD builder for a *working* queue. Field-by-field
   against `amd_aql.asm` (we have checked it against `kfd_mqd_v10.c`, not against
   this one; the PM4/AQL differences are legitimate, any others are not).
3. **The EOP fetcher strobe**: `kiq_init_register` does *not* strobe
   `CP_HQD_EOP_RPTR.INIT_FETCHER`; `kgd_hqd_load` (KFD user queue) does. We adopted
   the KFD form. If the kernel-queue form is the right one for us, the strobe is not
   merely useless, it may be what wedges.
4. **MEC HPD/EOP** — `gfx_v10_0_mec_init` gives the MEC its own EOP buffer; our MQD
   points `EOP_BASE` somewhere of our own choosing.

Closed by measurement so far: the poller is off on a working system
(`CP_PQ_WPTR_POLL_CNTL = 0`, `_CNTL1 = 0`), and a doorbell alone does not wake a
queue that is not being scheduled.
