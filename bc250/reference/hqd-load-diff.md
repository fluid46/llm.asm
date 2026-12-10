# `amd_hqd_load` vs the two kernel references (host analysis, 2026-12-10)

The last structural comparison not yet written down. Three write sequences, in order.
Refs: `kfd_gfx_v10.c:209` (`kgd_hqd_load`, KFD user queue) and
`gfx_v10_0.c:7085` (`kiq_init_register`, kernel compute queue).

| # | ours (`amd_hqd_load`) | KFD `kgd_hqd_load` | kernel `kiq_init_register` |
|---|---|---|---|
| 1 | `GRBM_GFX_CNTL` select | select | *(caller selects)* |
| 2 | HQD block `0x1fa9..0x1fe0`, **skipping ACTIVE** | full 56-dword block | full block |
| 3 | `CP_HQD_PQ_RPTR_REPORT_ADDR{,_HI}` | in block | **explicit write** |
| 4 | `CP_HQD_PQ_WPTR_POLL_ADDR{,_HI}` | in block, **then explicit** | **explicit write** |
| 5 | `CP_HQD_PQ_DOORBELL_CONTROL` (`EN` forced) | same | same |
| 6 | MEC doorbell range *(only with `\LLMDOORBELL`)* | not written (KFD range set elsewhere) | `if (ring->use_doorbell)` |
| 7 | — | **`PQ_WPTR_LO/HI` = guessed wptr**, reconciled with RPTR | `PQ_WPTR_LO/HI` from MQD |
| 8 | — | — | `CP_HQD_VMID` explicit |
| 9 | — | — | `CP_HQD_PERSISTENT_STATE` explicit |
| 10 | poller `CNTL1`/`EN` *(only with `\LLMPOLLER`)* | `CNTL1` always (`if (wptr)`) | — |
| 11 | `CP_HQD_EOP_RPTR` = `INIT_FETCHER` | same | **not written** |
| 12 | `CP_HQD_ACTIVE` from MQD (1) | `ACTIVE=1` | `ACTIVE` from MQD |
| 13 | `CP_PQ_STATUS.DOORBELL_ENABLE` *(only with `\LLMDOORBELL`)* | not written | `if (ring->use_doorbell)` |
| 14 | `GRBM_GFX_CNTL` deselect | release | *(caller)* |

## The one difference that has a mechanism behind it

**Row 7.** KFD does not simply copy the MQD's write pointer into the queue. It computes
a *guessed* wptr that is reconciled with the read pointer the queue is currently at:

```c
uint32_t queue_size = 2 << REG_GET_FIELD(m->cp_hqd_pq_control, CP_HQD_PQ_CONTROL, QUEUE_SIZE);
uint64_t guessed_wptr = m->cp_hqd_pq_rptr & (queue_size - 1);
if ((m->cp_hqd_pq_wptr_lo & (queue_size - 1)) < guessed_wptr)
        guessed_wptr += queue_size;
guessed_wptr += m->cp_hqd_pq_wptr_lo & ~(queue_size - 1);
guessed_wptr += (uint64_t)m->cp_hqd_pq_wptr_hi << 32;
WREG32(CP_HQD_PQ_WPTR_LO, lower_32_bits(guessed_wptr));
```

The comment says why: *"WPTR==RPTR before starting the poll so the CP starts fetching new
commands from the right place."*

We write `PQ_WPTR_LO = 0` from the MQD unconditionally, without looking at what the queue
currently reports. On a queue that a previous Linux session left at some RPTR, that
leaves `WPTR < RPTR` - which describes an **empty ring**, and an empty ring is exactly
what "never fetches" looks like.

This is the same failure family as `\LLMDEQUEUE`: stale queue state from the previous
tenant. KFD guards against it on every load; we do not.

## Second difference, lower confidence

Row 11: `kiq_init_register` does **not** strobe `EOP_RPTR.INIT_FETCHER`; `kgd_hqd_load`
does. We adopted the KFD form. Neither reference is "the" answer for a hybrid queue, so
this stays as it is - but it is the reason the poller/fetcher order is worth having
behind a flag rather than assumed.

## Proposed change (not implemented)

`\LLMWPTRSYNC`: before enabling, compute the guessed wptr exactly as `kgd_hqd_load` does
(using the queue's current RPTR read back under the queue selection) and write it to
`PQ_WPTR_LO/HI` instead of the MQD's zero. It is ~15 instructions, purely additive, and
it belongs in the same cycle as `\LLMDEQUEUE` because both address stale state from the
previous tenant.
