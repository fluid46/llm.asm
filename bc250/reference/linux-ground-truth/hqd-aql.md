# CP HQD — the per-queue register file, and what an AQL queue needs

This is the block the M2 gate turns on, so it gets the full treatment: every
dword of the live window, both write orders in the kernel, and the one thing the
kernel does that we do not.

## The window

`CP_MQD_BASE_ADDR` … `CP_HQD_PQ_WPTR_HI` = GC local `0x1fa9` … `0x1fe0` =
**56 dwords**, one reserved hole (`0x1fb9`) with no register name. Abs dwords
`0x3209` … `0x3240`.

`kgd_hqd_load()` (`kernel_refs/kfd_gfx_v10.c:208`) copies exactly this range:

```c
mqd_hqd = &m->cp_mqd_base_addr_lo;                  /* MQD + 0x200 */
hqd_base = SOC15_REG_OFFSET(GC, 0, mmCP_MQD_BASE_ADDR);
for (reg = hqd_base; reg <= SOC15_REG_OFFSET(GC, 0, mmCP_HQD_PQ_WPTR_HI); reg++)
        WREG32_SOC15_IP(GC, reg, mqd_hqd[reg - hqd_base]);
```

So `struct v10_compute_mqd`'s HQD part starts at **MQD + 0x200** and is 56 dwords
long. Every MQD offset being 4 bytes low (`0x1fc`) put a reserved word in
`CP_MQD_BASE_ADDR` and shifted the whole queue descriptor — the bug behind the
"queue ACTIVE, RPTR 0" cycle.

## Live values, whole window (V, `umr --sbank 1 0 0 0`, 2026-12-10)

The queue is the kernel's **KIQ** ring: a *PM4 KMD* queue, not an AQL one. So it
pins the common fields and the transcribe-order, and says nothing about the
AQL-only bits (marked below).

| # | register | local | abs | live | decoded |
|---|---|---|---|---|---|
| 0 | `CP_MQD_BASE_ADDR` | `0x1fa9` | `0x03209` | `0x000000f4` | ⚠ see "address readback" |
| 1 | `CP_MQD_BASE_ADDR_HI` | `0x1faa` | `0x0320a` | `0x000000f4` | ⚠ |
| 2 | `CP_HQD_ACTIVE` | `0x1fab` | `0x0320b` | `0x00000001` | `ACTIVE=1` |
| 3 | `CP_HQD_VMID` | `0x1fac` | `0x0320c` | `0x00000000` | `VMID=0, IB_VMID=0` |
| 4 | `CP_HQD_PERSISTENT_STATE` | `0x1fad` | `0x0320d` | `0x0be05301` | `PRELOAD_REQ=1, PRELOAD_SIZE=0x53`, all QoS switches on, `CACHE_FULL_PACKET_EN=1` |
| 5 | `CP_HQD_PIPE_PRIORITY` | `0x1fae` | `0x0320e` | `0x00000002` | `2` |
| 6 | `CP_HQD_QUEUE_PRIORITY` | `0x1faf` | `0x0320f` | `0x0000000f` | `15` |
| 7 | `CP_HQD_QUANTUM` | `0x1fb0` | `0x03210` | `0x00000111` | `EN=1, SCALE=1, DURATION=1` |
| 8 | `CP_HQD_PQ_BASE` | `0x1fb1` | `0x03211` | `0x00000000` | ⚠ |
| 9 | `CP_HQD_PQ_BASE_HI` | `0x1fb2` | `0x03212` | `0x00000000` | ⚠ |
| 10 | `CP_HQD_PQ_RPTR` | `0x1fb3` | `0x03213` | `0x00000000` | ring read pointer, dwords |
| 11 | `CP_HQD_PQ_RPTR_REPORT_ADDR` | `0x1fb4` | `0x03214` | `0x00000000` | ⚠ |
| 12 | `CP_HQD_PQ_RPTR_REPORT_ADDR_HI` | `0x1fb5` | `0x03215` | `0x00000000` | |
| 13 | `CP_HQD_PQ_WPTR_POLL_ADDR` | `0x1fb6` | `0x03216` | `0x00000000` | only used if `CP_PQ_WPTR_POLL_CNTL.EN=1` |
| 14 | `CP_HQD_PQ_WPTR_POLL_ADDR_HI` | `0x1fb7` | `0x03217` | `0x00000000` | |
| 15 | `CP_HQD_PQ_DOORBELL_CONTROL` | `0x1fb8` | `0x03218` | `0xe0000018` | `DOORBELL_EN=1, DOORBELL_OFFSET=6` (= 24 B), `SCHD_HIT=1`, `HIT=1`, `BIF_DROP=0` |
| 16 | `CP_HQD_PQ_CONTROL` | `0x1fba` | `0x0321a` | `0xf030890a` | `QUEUE_SIZE=10` (8 KiB), `RPTR_BLOCK_SIZE=9`, `MIN_AVAIL_SIZE=3`, `UNORD_DISPATCH=1`, `TUNNEL_DISPATCH=1`, `PRIV_STATE=1`, `KMD_QUEUE=1`, `PQ_EMPTY=1` |
| 17 | `CP_HQD_IB_BASE_ADDR` | `0x1fbb` | `0x0321b` | `0x00000000` | ⚠ |
| 18 | `CP_HQD_IB_BASE_ADDR_HI` | `0x1fbc` | `0x0321c` | `0x00000000` | |
| 19 | `CP_HQD_IB_RPTR` | `0x1fbd` | `0x0321d` | `0x00000005` | `CONSUMED_OFFSET=5` — the MEC *did* consume indirect-buffer dwords |
| 20 | `CP_HQD_IB_CONTROL` | `0x1fbe` | `0x0321e` | `0x00300000` | `MIN_IB_AVAIL_SIZE=3`, `IB_SIZE=0` |
| 21 | `CP_HQD_IQ_TIMER` | `0x1fbf` | `0x0321f` | `0` | |
| 22 | `CP_HQD_IQ_RPTR` | `0x1fc0` | `0x03220` | `0` | |
| 23 | `CP_HQD_DEQUEUE_REQUEST` | `0x1fc1` | `0x03221` | `0` | |
| 24 | `CP_HQD_DMA_OFFLOAD` | `0x1fc2` | `0x03222` | `0` | |
| 25 | `CP_HQD_SEMA_CMD` | `0x1fc3` | `0x03223` | `0` | |
| 26 | `CP_HQD_MSG_TYPE` | `0x1fc4` | `0x03224` | `0` | |
| 27–30 | `CP_HQD_ATOMIC{0,1}_PREOP_{LO,HI}` | `0x1fc5..0x1fc8` | | `0` | |
| 31 | `CP_HQD_HQ_SCHEDULER0` | `0x1fc9` | `0x03229` | `0x400080c0` | scheduler state word (not a field table field) |
| 32 | `CP_HQD_HQ_CONTROL0` | `0x1fca` | `0x0322a` | `0` | |
| 33 | `CP_MQD_CONTROL` | `0x1fcb` | `0x0322b` | `0x00000100` | `VMID=0, PRIV_STATE=1` |
| 34 | `CP_HQD_HQ_STATUS1` | `0x1fcc` | `0x0322c` | `0` | |
| 35 | `CP_HQD_HQ_CONTROL1` | `0x1fcd` | `0x0322d` | `0` | |
| 36 | `CP_HQD_EOP_BASE_ADDR` | `0x1fce` | `0x0322e` | `0x00000000` | ⚠ |
| 37 | `CP_HQD_EOP_BASE_ADDR_HI` | `0x1fcf` | `0x0322f` | `0` | |
| 38 | `CP_HQD_EOP_CONTROL` | `0x1fd0` | `0x03230` | `0x00000008` | `EOP_SIZE=8` = 2^(8+1) dwords = 2048 B |
| 39 | `CP_HQD_EOP_RPTR` | `0x1fd1` | `0x03231` | `0x40000008` | `RPTR=8`, **`RPTR_EQ_CSMD_WPTR=1`**, `INIT_FETCHER=0` (fetcher already started) |
| 40 | `CP_HQD_EOP_WPTR` | `0x1fd2` | `0x03232` | `0x00000008` | equals `EOP_RPTR` → EOP ring drained |
| 41 | `CP_HQD_EOP_EVENTS` | `0x1fd3` | `0x03233` | `0` | |
| 42–43 | `CP_HQD_CTX_SAVE_BASE_ADDR_{LO,HI}` | `0x1fd4`/`0x1fd5` | | `0` | CWSR disabled |
| 44 | `CP_HQD_CTX_SAVE_CONTROL` | `0x1fd6` | `0x03236` | `0` | |
| 45–48 | `CP_HQD_CNTL_STACK_{OFFSET,SIZE}`, `CP_HQD_WG_STATE_OFFSET`, `CP_HQD_CTX_SAVE_SIZE` | `0x1fd7..0x1fda` | | `0` | no LDS, no CWSR |
| 49 | `CP_HQD_GDS_RESOURCE_STATE` | `0x1fdb` | `0x0323b` | `0` | no GDS/OA |
| 50 | `CP_HQD_ERROR` | `0x1fdc` | `0x0323c` | `0` | **read this first on a dead queue**: `AQL_ERROR`, `PQ_UTCL1_ERROR`, `IB_UTCL1_ERROR`, `SUA_ERROR`, `EDC_ERROR_ID` |
| 51 | `CP_HQD_EOP_WPTR_MEM` | `0x1fdd` | `0x0323d` | `0x00000008` | memory-mirrored EOP wptr |
| 52 | `CP_HQD_AQL_CONTROL` | `0x1fde` | `0x0323e` | `0` | 0 for a PM4 ring; AQL sets `CONTROL0_EN=1, CONTROL0=1` (S) |
| 53 | `CP_HQD_PQ_WPTR_LO` | `0x1fdf` | `0x0323f` | `0x00000200` | 512 dwords already submitted |
| 54 | `CP_HQD_PQ_WPTR_HI` | `0x1fe0` | `0x03240` | `0` | |

### Address readback is not trustworthy (V observation, ? explanation)

`CP_MQD_BASE_ADDR == CP_MQD_BASE_ADDR_HI == 0xf4`, `CP_HQD_PQ_BASE == _HI == 0`,
`PQ_RPTR_REPORT_ADDR == 0`, `IB_BASE_ADDR == 0`, `EOP_BASE_ADDR == 0` — on a queue
that is demonstrably live. Two candidate explanations: the CP's HQD file latches
only control/status fields for readback, or umr's `-sb` read lands in a HQD
instance whose address fields are shadowed elsewhere. Either way:

**Do not use base-address readback to check whether your queue load worked.**
Use `CP_HQD_ACTIVE`, `CP_HQD_PQ_CONTROL`, `CP_HQD_PQ_WPTR_LO` (write landed),
`CP_HQD_PQ_RPTR` (CP consumed) and `CP_HQD_ERROR` (nothing broke). This matters
for the M2 gate: "RPTR stays 0" is meaningful exactly because RPTR is a field
that *does* read back.

## Two write orders in the kernel, and why we follow the second

**(a) KMD queue — `gfx_v10_0_kiq_init_register()` (`gfx_v10_0.c:~7070`)**

A hand-written subset in a fixed order: disable doorbells → EOP base/size →
`CP_MQD_BASE_ADDR`/HI → `CP_MQD_CONTROL` → `CP_HQD_PQ_BASE`/HI →
`CP_HQD_PQ_CONTROL` → rptr report addr → wptr poll addr → `CP_MEC_DOORBELL_RANGE_LOWER/UPPER`
→ doorbell control → wptr lo/hi → `CP_HQD_VMID` → `CP_HQD_PERSISTENT_STATE` →
**`CP_HQD_ACTIVE` last** → `CP_PQ_STATUS.DOORBELL_ENABLE=1`.

`CP_MEC_DOORBELL_RANGE_LOWER/UPPER` (local `0x1dfc`/`0x1dfd`, abs `0x0305c`/`0x0305d`) and
`CP_PQ_STATUS.DOORBELL_ENABLE` (local `0x1e58`, abs `0x030b8`) are the three registers we
never touch; they
tell the MEC which doorbell indices belong to it — without them a doorbell
write is not routed to this queue. Note the range is in **bytes**: `index * 2 << 2`.

**(b) KFD user AQL queue — `kgd_hqd_load()` (`kfd_gfx_v10.c:208`)**

1. `acquire_queue()` → `nv_grbm_select(me, pipe, queue, vmid)` = one write to
   `GRBM_GFX_CNTL` (`soc15.c:364`): `PIPEID[1:0]`, `MEID[3:2]`, `VMID[7:4]`,
   `QUEUEID[15:8]`. `mec = pipe_id / num_pipe_per_mec + 1`, so the first MEC pipe
   is **ME 1**, which is also exactly `umr -sb 1 0 0 0`.
2. copy all 56 dwords (`CP_HQD_ACTIVE` included, then re-written below).
3. **force `DOORBELL_EN=1`** — `REG_SET_FIELD(m->cp_hqd_pq_doorbell_control, …,
   DOORBELL_EN, 1)` with the comment *"Activate doorbell logic before triggering
   WPTR poll."*
4. if `wptr`: recompute a 64-bit `guessed_wptr` (rptr + ring mask arithmetic),
   write `CP_HQD_PQ_WPTR_LO/HI`, write `CP_HQD_PQ_WPTR_POLL_ADDR/HI`, then
   `CP_PQ_WPTR_POLL_CNTL1 = get_queue_mask(pipe, queue)` — bit
   `pipe * num_queue_per_pipe + queue`.
5. **start the EOP fetcher**: `CP_HQD_EOP_RPTR |= INIT_FETCHER(31)`.
6. `CP_HQD_ACTIVE = 1`, then `release_queue()` (`GRBM_GFX_CNTL = 0`).

Our `amd_hqd_load` follows (b): block copy with `ACTIVE` skipped, then doorbell
enable, poller arm, EOP fetcher, `ACTIVE` last. Two deviations remain, and they
are the two candidates for the M2 timeout.

## Deviation 1 — the submit path: there is no MMIO wptr for a MEC queue (S, strong)

`gfx_v10_0_ring_set_wptr_compute()` (`gfx_v10_0.c:8612`):

```c
if (ring->use_doorbell) {
        atomic64_set((atomic64_t *)ring->wptr_cpu_addr, ring->wptr);
        WDOORBELL64(ring->doorbell_index, ring->wptr);
} else {
        dev_warn_once(adev->dev, "%s requires doorbell!\n", __func__);
}
```

and `get_wptr_compute()` returns 0 with the same warning. The **GFX** ring has the
MMIO fallback (`CP_RB0_WPTR`), the **compute/MEC** ring does not: the kernel
states outright that a MEC queue requires a doorbell.

Our `amd_aql_submit` writes `CP_HQD_PQ_WPTR_LO` over MMIO and expects the MEC to
notice. Nothing in amdgpu does that for a MEC queue, so it is our own
construction and the most likely reason the packet is never fetched. Two ways out,
cheapest first:

1. **Arm the CP's wptr poller** (no BAR2 needed): `CP_HQD_PQ_WPTR_POLL_ADDR` =
   GPU VA of a 64-bit wptr word in mapped memory, `CP_PQ_WPTR_POLL_CNTL1` = queue
   mask, `CP_PQ_WPTR_POLL_CNTL` = `EN[31] | PERIOD[7:0]`. The CP then reads the
   wptr from memory on its own schedule; a submit is a memory write plus a
   `wmb`. `POLL_ACTIVE[30]` tells you a poll is in flight.
2. **A real doorbell**: map BAR2 (2 MiB at `0xd0000000`), set
   `CP_HQD_PQ_DOORBELL_CONTROL.DOORBELL_OFFSET`, `CP_MEC_DOORBELL_RANGE_LOWER/UPPER`,
   `CP_PQ_STATUS.DOORBELL_ENABLE=1`, then write the wptr value to the doorbell.

The KIQ does both (doorbell *and* poller address), which is why either alone is
worth a cycle.

## Deviation 2 — `CP_HQD_PQ_CONTROL` for AQL vs the live PM4 queue (S + V)

KFD's `update_mqd()` (`kfd_mqd_v10.c:166`):

```c
m->cp_hqd_pq_control  = 5 << CP_HQD_PQ_CONTROL__RPTR_BLOCK_SIZE__SHIFT;
m->cp_hqd_pq_control |= ffs(q->queue_size / 4) - 2;         /* QUEUE_SIZE */
/* AQL only: */
m->cp_hqd_pq_control |= NO_UPDATE_RPTR | 2 << SLOT_BASED_WPTR | QUEUE_FULL_EN;
m->cp_hqd_pq_doorbell_control |= DOORBELL_BIF_DROP;
```

| field | KFD AQL (S) | live PM4 KMD (V) | note |
|---|---|---|---|
| `QUEUE_SIZE` | `ffs(bytes/4) - 2` → 9 for 4 KiB | `10` (8 KiB ring) | same encoding, different ring size |
| `RPTR_BLOCK_SIZE` | **5** (hardcoded `5 << 8`) | **9** | KMD computes `order_base_2(4096/4) - 1 = 9`, i.e. one block = 4 KiB. **Divergence worth one test**: 5 means 32-dword rptr blocks |
| `MIN_AVAIL_SIZE` | 3 | 3 | match |
| `NO_UPDATE_RPTR` | 1 | 0 | AQL only |
| `SLOT_BASED_WPTR` | 2 | 0 | AQL only — wptr counts 64-byte slots |
| `QUEUE_FULL_EN` | 1 | 0 | AQL only |
| `PRIV_STATE` | 0 (user) / 1 (KMD) | 1 | |
| `KMD_QUEUE` | 0 (user) / 1 (KMD) | 1 | |
| `UNORD_DISPATCH` / `TUNNEL_DISPATCH` | 1 / 0 | 1 / 1 | |

If the queue loads, goes ACTIVE, and still never fetches, `RPTR_BLOCK_SIZE=9`
(the value the working queue actually holds) is the next single-field change to
try — it costs one boot and no code.

**Write-pointer units (S, and a real bug we had).** KFD's `load_mqd` passes
`wptr_shift = 4` for `KFD_QUEUE_FORMAT_AQL` and 0 for PM4: an AQL wptr counts
**64-byte packets**, a PM4 wptr counts dwords. Writing a dword offset to an AQL
queue tells the CP the queue is 16× further ahead than it is, so it never fetches
the packet that is actually there.

## What to check when the queue is dead, in order

1. `CP_HQD_ACTIVE == 1` (load landed, queue not deactivated).
2. `CP_HQD_ERROR == 0` (`AQL_ERROR`, `PQ_UTCL1_ERROR` — a UTCL1 error means the
   ring's VA is not mapped for that VMID, i.e. a GPUVM problem, not a CP problem).
3. `CP_HQD_PQ_CONTROL.PQ_EMPTY` — 0 once the CP has something to do.
4. `CP_HQD_PQ_RPTR` moved (the CP fetched). If it never moves, the wake path is
   wrong → Deviation 1.
5. `CP_HQD_EOP_RPTR.RPTR` / `CP_HQD_EOP_EVENTS` — the completion signal is an EOP
   write; a moved RPTR with no EOP event means the EOP ring address is wrong.
6. `GRBM_STATUS.CP_BUSY`, `CP_STAT` — nonzero means the CP is stuck, not idle.

## Live MEC scheduler state, read on the working GPU (2026-12-10)

Captured while a normal Linux/amdgpu boot was up, `umr` against the KIQ queue and
the CP globals:

| register | value | note |
|---|---|---|
| `RLC_CP_SCHEDULERS` | **`0x5850c0c8`** | low byte `0xc8` = enable(bit 7) \| me=2 \| pipe=1 \| queue=0, i.e. exactly the encoding `gfx_v10_0_kiq_setting()` writes. **Not zero, and we have never written this register.** |
| `CP_PQ_STATUS` | `0x00000002` | `DOORBELL_ENABLE` only; `DOORBELL_UPDATED`/`_EN` both 0 — which is why our earlier "the CP saw no doorbell" reading was meaningless |
| `CP_MEC_DOORBELL_RANGE_UPPER` | `0x00000450` | matches what our doorbell path now writes |
| `CP_HQD_PQ_CONTROL` (KIQ) | `0xf030890a` | PM4 kernel ring: `KMD_QUEUE`/`PRIV_STATE`/`TORD`/`TUNNEL`, `RPTR_BLOCK_SIZE=9` |
| `CP_HQD_PQ_DOORBELL_CONTROL` | `0xe0000018` | `DOORBELL_EN` \| offset field 6 (= byte 24, slot 3) |
| `CP_HQD_PERSISTENT_STATE` | `0x0be05301` | every QoS switch bit plus `PRELOAD_REQ`/`PRELOAD_SIZE` |
| `CP_HQD_IB_CONTROL` | `0x00300000` | `3 << 20`, as we write |
| `CP_HQD_EOP_CONTROL` | `0x00000008` | EOP size field 8, as we compute |
| `CP_HQD_VMID` | `0` | matches |

**What this adds to the M2 hunt.** `RLC_CP_SCHEDULERS` is the one register in this
list that neither our bring-up nor any previous dump has ever touched, and it is
non-zero on a working system with a queue actively being scheduled. It encodes
ME/pipe/queue and an enable bit — a plausible reason a queue that is correctly
*described* is never *scheduled*. Next cycle should write it, in the
`kiq_setting()` form, for our queue's ME/pipe/queue.

Caveat: `kiq_setting` is called only for the KIQ, and a KQC does not write it. So
this is a candidate, not a conclusion — worth exactly one cycle, and the same cycle
should read the register back to confirm the write lands.

**Also note:** `/tmp` does not survive a reboot on this board, so a probe binary
shipped there is gone after the boot it was meant to run on. Ship it to `/root`
instead.

### `RLC_CP_SCHEDULERS` decoded (workqueue item 1)

`RLC_CP_SCHEDULERS` holds **four scheduler slots, one per byte**
(`RLC_CP_SCHEDULERS__scheduler0..3`, shifts 0/8/16/24, masks 0x000000FF…
0xFF000000). Each byte is a queue descriptor, which is why `kiq_setting` writes
`(me << 5) | (pipe << 3) | queue` into one byte and ORs `0x80`:

```
bit 7    enable
bits 6:5 me
bits 4:3 pipe
bits 2:0 queue
```

The live working value `0x5850c0c8` therefore means:

| slot | raw | enable | me | pipe | queue |
|---|---|---|---|---|---|
| scheduler0 | `0xc8` | **1** | 2 | 1 | 0 |
| scheduler1 | `0xc0` | **1** | 2 | 0 | 0 |
| scheduler2 | `0x50` | 0 | 2 | 2 | 0 |
| scheduler3 | `0x58` | 0 | 2 | 3 | 0 |

Two slots are actively enabled, both on **me=2**. Note `ring->me = mec + 1` in
`gfx_v10_0_compute_ring_init`, so me=2 is MEC1 in that numbering — while our
`amd_hqd_select(1, 0, 0, 0)` programs MEID=1. The exact base of `umr --sbank`'s me
argument is not yet pinned down (a queue *is* readable there, and reads return live
values), so **do not conclude a slot mismatch from the numbering alone** — that is
what the next cycle's read-back has to settle.

What is solid: this register is the only one in the set that describes *which*
queues the RLC will schedule, it is non-zero on a working system, and we never write
it.

### `CP_HQD_PERSISTENT_STATE` field-by-field (workqueue item 5)

ours `0x00005301` vs live `0x0be05301`. Everything we set is right; six bits are
absent:

| field | shift | ours | live |
|---|---|---|---|
| `PRELOAD_REQ` | 0 | 1 | 1 |
| `PRELOAD_SIZE` | 8 | 19 | 19 |
| `WPP_SWITCH_QOS_EN` | 0x15 | 0 | **1** |
| `IQ_SWITCH_QOS_EN` | 0x16 | 0 | **1** |
| `IB_SWITCH_QOS_EN` | 0x17 | 0 | **1** |
| `EOP_SWITCH_QOS_EN` | 0x18 | 0 | **1** |
| `PQ_SWITCH_QOS_EN` | 0x19 | 0 | **1** |
| `CACHE_FULL_PACKET_EN` | 0x1b | 0 | **1** |
| `TC_OFFLOAD_QOS_EN` | 0x1a | 0 | 0 |
| `RESTORE_ACTIVE`/`RELAUNCH_WAVES`/`QSWITCH_MODE`/`DISP_ACTIVE` | 0x1c-0x1f | 0 | 0 |

The missing set is the QOS/switch cluster: the five `*_SWITCH_QOS_EN` bits plus
`CACHE_FULL_PACKET_EN`. `PQ_SWITCH_QOS_EN` is the one that sits on the packet queue we
are trying to get fetched, and `CACHE_FULL_PACKET_EN` governs packet caching, so this
is a plausible - though unproven - contributor to "the queue is described but never
scheduled". It is a one-constant change and belongs in the same cycle as the dequeue
fix rather than on its own.
