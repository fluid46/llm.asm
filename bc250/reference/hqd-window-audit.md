# The 56-dword HQD window: what a block copy actually overwrites

Generated from `gc_10_1_0_offset.h` for the range `0x1fa9..0x1fe0`. 55 registers, with
**index 16 (`0x1fb9`) reserved** - consistent with the long-standing note that the window
is "56 dwords with one hole".

## The rule this run's bug generalises to

`amd_hqd_load` copies the window from the MQD as a block. **After that copy, every
register in the window reads back the MQD's value, not the hardware's.** So:

- any *live* value you need must be read **before** the copy;
- any *diagnostic* read of a window register after the copy tells you about your own
  MQD, not about the CP.

That is exactly how `\LLMWPTRSYNC` was silently broken before its test caught it:
`CP_HQD_PQ_RPTR` (index 10) is inside the window, so the copy zeroed the live read
pointer and the reconcile step then saw 0.

## Two corrections this forces

1. **`CP_HQD_ERROR = 0` was never evidence.** It is index 51, inside the window, so the
   block copy writes the MQD's zero into it before any read. Every cycle where I cited
   "CP_HQD_ERROR=0, so the CP reports no fault" was reading our own stamped zero. That
   claim is withdrawn: we have **no** measurement of the CP's own error state.
2. **`CP_HQD_PQ_RPTR = 0` in the dumps is ambiguous in the same way** - it is also our
   zero until the CP writes it. It remains consistent with "never fetched", but it is
   not proof; the only trustworthy signal of a fetch is the rptr-report word in *our
   memory* (`\LLMR7.DAT` `0xF0004`), which the CP writes and we never touch.

## Registers in the window that carry live state

| idx | register | note |
|---|---|---|
| 2 | `CP_HQD_ACTIVE` | skipped by the copy, written last - correct |
| 3 | `CP_HQD_VMID` | set from the MQD; fine |
| 10 | `CP_HQD_PQ_RPTR` | **destroyed by the copy**; must be read first |
| 15 | `CP_HQD_PQ_DOORBELL_CONTROL` | rewritten after the copy with `DOORBELL_EN` |
| 17 | `CP_HQD_PQ_CONTROL` | set from the MQD; matches live |
| 24 | `CP_HQD_DEQUEUE_REQUEST` | copy clears it to 0 - desirable after a dequeue |
| 40 | `CP_HQD_EOP_RPTR` | rewritten after the copy with `INIT_FETCHER` |
| 51 | `CP_HQD_ERROR` | **stamped to 0 by the copy**; worthless as evidence |
| 54/55 | `CP_HQD_PQ_WPTR_LO/HI` | rewritten by `\LLMWPTRSYNC` when enabled |

## Consequence for the next cycle

To learn the CP's own error state we must either read `CP_HQD_ERROR` **before** the block
copy (same place `amd_hqd_live_rptr` is captured), or read it after a dequeue. Item **K**
below. Until then, "the CP reported no error" is not something we can claim.
