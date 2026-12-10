# Ideas to make the next board session mechanical

Written 2026-12-10, offline, board down, last power cycle spent. The point of this
document is not to add features: it is to convert the remaining work from *"find
out what's wrong"* into *"apply the patch we already wrote"*.

Ranked by cycles saved per unit of risk. My picks are marked **→ do now** / **→ next
boot** / **→ later**, and the reasoning is stated so it can be argued with.

---

## The shape of the problem

Three unknowns remain, and they are not equally expensive:

1. **Does the CP fetch our ring at all?** (RPTR frozen at 0.)
2. **Does it need a doorbell, or will the poller do?** Source says doorbell is what
   amdgpu uses, and that nothing ever enables the poller's `EN` bit.
3. **Is the ESL/GPUVM memory path even sound?** If the CP reads zeros from our ring,
   no amount of queue tuning will help.

Unknown 3 is the one nobody has tested, because everything so far exercised registers
(which work) but never *GPU-visible memory read by an engine* (which is unproven).

---

## A. One boot, several submit variants — the biggest cycle saver

**→ next boot, behind `\LLMAB`**

The current failure is *not a wedge*: cycle 4 loaded the queue, went ACTIVE, took our
write pointer, and simply never fetched — and the board came back every time. That
means the cheap failure mode is recoverable *within a single boot*:

```
load queue (doorbell off)  -> submit -> wait 200 ms -> RPTR moved?  yes: record A
dequeue (CP_HQD_DEQUEUE_REQUEST=1, poll ACTIVE==0)
load queue (poller EN on)  -> submit -> wait 200 ms -> RPTR moved?  yes: record B
dequeue
load queue (doorbell on)   -> submit -> wait 200 ms -> RPTR moved?  yes: record C
dequeue
write the bitmask of what worked to the marker, then the register dump
```

One boot answers "which of three mechanisms actually wakes the MEC", instead of three
boots — and it answers it as a *comparison* under identical silicon state, which is
stronger evidence than three separate runs.

Trade-offs: ~120 lines, and a variant could theoretically wedgen and cost the rest of
the matrix. Mitigations that make it worth it anyway: order the variants safest-first
(the exact cycle-4 configuration first, since silicon has already survived it), keep
the TCO armed around the whole thing, and write the bitmask to the marker *after each
variant* rather than only at the end — so even a wedge leaves the partial result.

This is the idea I would spend the one remaining cycle on if forced to choose one.

---

## B. Golden sequence test: diff our MMIO trace against the kernel's

**→ DONE.** `test_load_sequence` + the `AMD_MMIO_TRACE` hook in `amd_wreg32`.
It asserts the block/hole/DOORBELL_EN/INIT_FETCHER/ACTIVE-last contract and its
failure output prints the whole trace. Writing it found three mistakes in the test
itself and confirmed the driver's order is correct.

Every cycle so far found a *missing or misordered write*: no EOP fetcher, no poller
arm, `ACTIVE` before the base registers, the doorbell enable missing. All of those are
detectable in a diff of write sequences, with no hardware.

Instrument `amd_wreg32` in the smoke test to append `(offset, value)` to a trace, then
compare against an ordered expectation transcribed from `kgd_hqd_load`
(`kfd_gfx_v10.c:209-289`) with a source citation per line.

What it catches: a write we dropped, a write in the wrong order, a value that changed.
What it does not: whether the hardware honours any of it.

Cost: ~150 lines of test plus the expected trace. Pays for itself the first time
someone "simplifies" `hqd_load`.

---

## C. Widen the evidence each boot yields

**→ DONE.** `CP_HQD_ERROR`, `CP_HQD_DEQUEUE_REQUEST`, `CP_HQD_EOP_RPTR` in the
dump; marker `0x8FB` carries the rptr word the CP writes into our memory.

A failed boot currently tells us "timeout". These four additions are nearly free and
make one boot worth several:

| add | why it matters |
|---|---|
| `CP_HQD_ERROR` (0x1fdc) | the CP's own reason a queue failed — invalid MQD, doorbell range, VMID. We have never read it |
| `CP_HQD_DEQUEUE_REQUEST` | whether a dequeue is stuck, which would explain a frozen ACTIVE |
| **the rptr-report page** | the CP writes the read pointer *into memory* we own. Reading it distinguishes "never fetched" from "fetched, but `CP_HQD_PQ_RPTR` reads stale". We have this page mapped and have never looked at it |
| `CP_HQD_EOP_RPTR` | whether the EOP fetcher took the `INIT_FETCHER` strobe |

The rptr page is the important one: it is the only *CP-authored* evidence available
without any new engine.

---

## D. An SDMA copy as a memory/GPUVM oracle

**→ later (biggest new capability)**

`amd_bringup` loads SDMA0/SDMA1 firmware through the PSP but there is **no SDMA ring
driver** — `grep` finds firmware staging only. An SDMA ring is much simpler than a MEC
queue: no AQL, no MQD window, no doorbell-vs-poller question. Roughly 150 lines:
ring base/control, one `COPY` packet, submit, poll the fence.

Why it is worth the lines: it separates unknown 3 from unknowns 1 and 2. Fill a buffer
with a pattern, SDMA-copy it to a second buffer, compare on the CPU.

- Copies correctly → BAR5 writes work, GPUVM identity map works, GPU-readable memory
  works, and submit/poll works. The fault is MEC-specific, i.e. the queue, not the VM.
- Copies garbage or hangs → the memory path is broken and the MEC was never the
  problem. Every MEC theory would have been a waste.

It is also the safest possible place to learn the doorbell mechanics, because SDMA
failures are their own diagnostic rather than an AQL timeout.

Risk: a new engine can wedge. Gate behind `\LLMSDMA`, and note that the failure is
informative even if it wedges — but it costs the boot, so run it in its own cycle.

---

## E. Get a real AQL queue out of Linux (no Vulkan needed)

**→ program WRITTEN and compile-clean** (`bc250/tools/kfd_aql_probe.c`); it just
needs to run on the board. It creates a real AQL queue via `AMDKFD_IOC_CREATE_QUEUE`
and prints the exact `umr --sbank` commands to read the live HQD for that queue,
holding it open for 60 s while you do.

The research pass concluded an AQL reference queue needs a Vulkan compute dispatch, and
that there are no Vulkan headers. That conclusion skipped a simpler route: **`/dev/kfd`
ioctls directly**. `AMDKFD_IOC_CREATE_QUEUE` with `KFD_IOC_QUEUE_TYPE_COMPUTE_AQL` makes
amdgpu build a real AQL MQD, and then

```
umr -uq kfd      # or read the MQD via the cp_mqd_base_addr in the queue properties
```

gives us the ground truth for exactly the fields we have been guessing about:
`SLOT_BASED_WPTR`, `NO_UPDATE_RPTR`, `QUEUE_FULL_EN`, `RPTR_BLOCK_SIZE` (5 or 9 for a
real AQL queue), `DOORBELL_OFFSET` (does KFD assign one?), `EOP_CONTROL`,
`PERSISTENT_STATE`.

Cost: ~200 lines of C with hand-declared structs (the same approach the Vulkan note
proposed, minus Vulkan). It allocates a KFD queue, which the kernel reclaims when the
process exits. Read-only in terms of risk.

This is the highest-confidence answer available for unknown 2, and it runs entirely on
the working Linux GPU — no EFI boot, no GPU cycle.

---

## F. `safe-default` must not point at an entry that does not exist

**→ DONE.** It verifies the entry and runs `setup` to generate it if absent.

If `Linux-no-amdgpu` is absent (a regenerated `limine.conf`, a fresh install), setting
`LoaderEntryDefault` to it could fall through to the first entry — which is the image.
The safety mechanism would then *cause* the loop it exists to prevent. It must verify
the entry exists, and generate it (the code is in `cmd_setup`) if it does not.

---

## G. A typo in a flag name fails silently

**→ DONE.** `tests/flag_names.py`; it found two undocumented flags and one dead
(`\LLMPSPFW`, removed).

`\LLMDOORBELL` vs `\LLMDOORBEL` is the difference between "ran the experiment" and
"quietly ran the baseline", and nothing would say so. A host test asserting every flag
string is distinct and matches the documented set costs ten lines.

---

## H. One command to resume

**→ DONE.** `bc250/tools/bc250-resume.sh`.

`bc250-resume.sh`: check reachability → run `bc250-capture.sh` → print the ordered
checklist with live preflight status. The next session should start with one command,
not with reading a document to remember the order.

---

## I. Smaller things, in case they matter

- **AQL packet header self-check.** 64-byte header: kind=2, dims, workgroup, grid,
  `kernel_object`, `kernarg_address`, `completion_signal`. Assert offline against the
  spec. Not the current blocker (RPTR never moved), but if RPTR *does* move and nothing
  completes, this is the next place to look — and it is cheap to rule out now.
- **CSB (clear state) is never programmed.** The reference does it, `RLC_CSIB_*` read 0,
  and the RLC runs without it. Low confidence it matters for the MEC, but it is a known
  deviation worth listing before it becomes folklore.
- **`CP_MAX_CONTEXT`** is in the dump; confirm the MEC actually advertises the queues we
  assume, rather than despatching into a queue slot it does not have.
- **40 CU unlock** stays post-inference. It is a fused config change with its own risk
  and no bearing on whether a queue fetches.

---

## What I would actually do, in order

1. **Now, offline:** F, G, H, C (all cheap), then B (the sequence diff).
2. **Next boot, no GPU cycle:** E on Linux — settle the AQL field question for good.
3. **Next cycle:** A behind `\LLMAB`, baseline first, TCO armed, partial results to the
   marker after each variant.
4. **If A is inconclusive:** D, because it is the only way to tell a memory fault from a
   queue fault.

## The thing I would avoid

Tuning more MEC registers by inference. `kfd_mqd_v10.c` and `gfx_v10_0.c` between them
account for every field we write, and the MQD now matches field for field. The unknown
is not "which value" — it is "which mechanism wakes the queue", and no amount of
reading settles that. Ideas A and E are the ones that answer it with evidence instead
of another hypothesis.
