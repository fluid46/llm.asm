# Kernel compute queue vs KFD user AQL queue (workqueue item 8)

Every claim here was read out of the kernel source in `bc250-community/kernel_refs/`
during 2026-12-10. It exists because our driver is a **hybrid of the two**, and that
hybrid is the one configuration nobody in amdgpu exercises.

| | kernel compute queue (KCQ / KIQ) | KFD user AQL queue |
|---|---|---|
| MQD builder | `amdgpu_ring_init_mqd` | `kfd_mqd_v10.c:update_mqd` |
| `CP_HQD_PQ_CONTROL` | PM4 ring: `RPTR_BLOCK_SIZE=9` (`order_base_2(page/4)-1`), `KMD_QUEUE` \| `PRIV_STATE` \| `UNORD`/`TUNNEL`, no `NO_UPDATE_RPTR`/`SLOT_BASED_WPTR`/`QUEUE_FULL_EN` | AQL: `RPTR_BLOCK_SIZE=5`, `NO_UPDATE_RPTR` \| `SLOT_BASED_WPTR=2` \| `QUEUE_FULL_EN` |
| HQD load | `gfx_v10_0_kiq_init_register`: direct block write, POLL/RPTR addrs, doorbell range + control, WPTR, VMID, PERSISTENT_STATE, **ACTIVE**, then `CP_PQ_STATUS.DOORBELL_ENABLE` | `kgd_hqd_load`: same block, then force `DOORBELL_EN`, arm `POLL_ADDR`+`CNTL1`, **strobe `EOP_RPTR.INIT_FETCHER`**, ACTIVE last |
| `MAP_QUEUES` | **not sent.** KCQ is brought up by register writes alone | sent on the KIQ under hardware scheduling (`gfx10_kiq_map_queues`), carrying the doorbell index and MQD address |
| Doorbell | **always** (`ring->use_doorbell = true`), index from `doorbell_index.mec_ring0 + id` | allocated per queue by the doorbell manager, `DOORBELL_OFFSET` from `q->doorbell_off` |
| EOP buffer | slice of the MEC's own `hpd_eop_obj` (`+ id * GFX10_MEC_HPD_SIZE`) | `eop_buffer_address` supplied by userspace |
| VMID / PASID | vmid 0 | its own vmid + PASID; PASID flush matters for teardown |
| `RLC_CP_SCHEDULERS` | written **once**, by `kiq_setting`, to tell the RLC which slot is the KIQ | never |
| Termination | `CP_HQD_ACTIVE=0` (and per amdgpu-wddm M58, that is *not* enough after a halt: dequeue while the MEC still runs) | `kgd_hqd_destroy`: dequeue request, poll ACTIVE, then teardown |

## Why the table matters

Our driver takes: the **AQL MQD** (user-style `PQ_CONTROL`), the **kernel-style direct
HQD load** (no `MAP_QUEUES`), a **hand-chosen doorbell** rather than an allocated one,
and it **never writes `RLC_CP_SCHEDULERS`**.

Each half is legitimate; the combination is not something amdgpu ever runs:

- **kernel-style, done properly** means PM4 `PQ_CONTROL` and no `MAP_QUEUES`. It is the
  path `kiq_init_register` validates, but it cannot dispatch AQL packets.
- **user-style, done properly** means AQL `PQ_CONTROL` *and* `MAP_QUEUES` on the KIQ,
  which is the path KFD validates.
- we are AQL without `MAP_QUEUES` — which is exactly the case the earlier
  "no MAP_QUEUES needed" conclusion failed to cover, because that conclusion was drawn
  from the *kernel* queue path, which does not use AQL.

So the honest status of the withdrawn KIQ conclusion is: withdrawing it was right for a
*kernel* queue, and it says nothing about an AQL queue. Candidate 1
(`RLC_CP_SCHEDULERS`) and the `\LLMDEQUEUE`/`\LLMSLOT` changes remain the cheap tests,
but if they all fail, the next structural question is whether an AQL queue can be
scheduled **without** `MAP_QUEUES` at all.
