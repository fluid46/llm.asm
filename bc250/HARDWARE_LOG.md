# Hardware cycle log — BC-250

## Recovery first (rule added 2026-12-10, after the last power cycle was spent)

**No GPU image is deployed until the board can get itself back.** The old
arrangement was assumptions, not a mechanism: a watchdog that had never been
observed to fire, and a boot fallback that only worked if the payload rewrote
Limine's remembered-entry variable before its first GPU access. Die before that
write — or have it fail silently, which it can, since efivarfs entries may be
immutable and the cycle tool strips that flag while the image does not — and every
boot runs the image again. A deterministic early fault then loops until someone
picks an entry by hand. That is a power cycle produced by the safety net.

Order of operations, and each step is verified before the next:

1. `bc250-cycle.sh safe-default on` — `remember_last_entry: no`,
   `LoaderEntryDefault = Linux-no-amdgpu`. Recovery becomes a property of the
   bootloader config, not of the payload. Confirm with a reboot: it must land on
   the amdgpu-free entry, and *stay* there on a second reboot.
2. `bc250-tco-test.sh` — panics with `kernel.panic` as a backstop, so the test
   cannot itself cost a power cycle. Returns in ~the watchdog timeout if the FCH
   TCO fired, ~the panic timeout if it did not. Only the first answer makes a
   hard hang recoverable.
3. `\LLMTCO` cycle — arms the watchdog for 60 s and records the read-back of
   `WDT_CONTROL`/`WDT_COUNT` as marker payloads (0xE0B, 0xE0C), then disarms. No
   spin, no GPU: it answers "are our writes what arms it", which the Linux test
   cannot.
4. `bc250-preflight.sh` must print PASS. `bc250-deploy.sh` refuses otherwise.
5. `bc250-guard.service` re-asserts 1 and 3 on every boot and salvages the
   previous boot's evidence.

Why the guard matters as much as the default: a one-shot that survives into Linux
means Limine did not consume it, and that is the loop; a regenerated `limine.conf`
can quietly restore an amdgpu default and turn the fallback back into the thing
that hangs.

The logic is tested offline (`bc250/tools/test-recovery.sh`, 10 fixtures). It
earned that: the first version of the amdgpu check only required a blacklist *if
the cmdline mentioned amdgpu*, so an entry named `Linux-no-amdgpu` that said
nothing about amdgpu at all passed — the exact case where the name lies.

One entry per hardware boot of the bare-metal image: what changed, what the board
said, what it means. Newest last. Marker codes are decoded by
`bc250-cycle.sh status`; the full map is in `BRINGUP_RUNBOOK.md`.

---

## 2026-12-10 — M2 gate: from "nothing happens" to "the MEC is alive"

Four cycles. The first three returned cleanly in ~50 s each; the fourth wedged and
needed a power cycle (details under cycle 4).

### 1 — bring-up only (no `\LLMM2`), image `473e470a`
**Marker `0xf000`** — full bring-up success with all the audit fixes. First time
the whole 10b → 11 → 12 chain completed on silicon with correct MQD offsets, AQL
write-pointer units, MTYPE, PTE aperture and ACK handling.
Board returned in ~50 s, no TCO reset.

### 2 — M2 gate, image `473e470a`
**`\LLMFAIL.DAT` code `0x01`** (`M2_FAIL_IMG_ALLOC`): the *first* M2 allocation
failed, with a clean bring-up behind it.
Cause: `driver_alloc` rounded the **size** up to 2 MiB for the GTT path, so the
four queue structures (MQD 2 KiB, ring 4 KiB, EOP 2 KiB, rptr 4 KiB) consumed the
entire 8 MiB queue pool and left nothing for the image/kernarg/result/completion.
Fixed: page granularity for every path (2 MiB alignment returns with the block
mapping path, where it belongs to tensor allocations).

### 3 — M2 gate, image `5660ebbe`
**`\LLMFAIL.DAT` code `0x0C`** (`M2_FAIL_TIMEOUT`) and every `CP_HQD_*` read 0.
Two things fell out:
- the HQD register file is **per-queue**: `kgd_hqd_load()` selects it first via
  `acquire_queue` → `lock_srbm((pipe/npp)+1, pipe, queue, vmid)`, i.e. a
  `GRBM_GFX_CNTL` write (ME 1 for the first MEC pipe). Added
  `amd_hqd_select`/`deselect`, covering both the block write and the wptr update.
- **reading `CP_HQD_*` with ME1 selected hung the bus** while ME0 reads returned 0
  — the MEC register block did not answer at all, i.e. the MEC had no microcode.
  Root cause: PSP mode jumped from stage 3 to stage 9, skipping the CP ucode loads.
  That is only safe in amdgpu because its RLC autoload moves the CP images into
  place, and `AUTOLOAD_RLC` never runs on this part (`autoload_supported =
  false`). Stages 6–8 now run in both modes.

### 4 — M2 gate, image `d87b7b5b` + CP-ucode fix: **the queue came alive**
**`CP_HQD_ACTIVE=1`, `CP_HQD_PQ_BASE=0x75ef90`, `CP_HQD_PQ_CONTROL=0x08084509`
(our value), `CP_HQD_PQ_WPTR_LO=1` (our submit landed) — but `CP_HQD_PQ_RPTR=0`.**
So: the MEC was running, our queue was loaded and active, our write pointer
reached it, and the CP simply never fetched the ring.

`kgd_hqd_load()` does three things we were missing, in this order before enabling
the queue: force `DOORBELL_EN=1`; point `CP_HQD_PQ_WPTR_POLL_ADDR` at the write
pointer and arm `CP_PQ_WPTR_POLL_CNTL1` with the queue mask; and strobe
`CP_HQD_EOP_RPTR.INIT_FETCHER`. **Without the EOP fetcher the queue never reads the
ring at all.** All three implemented.

### 5 — M2 gate, image `d87b7b5b` (with fetcher + poller + doorbell): **WEDGED**
No return in ~5 minutes; TCO did not recover the machine. Needs a power cycle.

Likely why the reset did not save it: the image's own fallback pointed Limine at
the *amdgpu* entry, so after the TCO reset Linux booted amdgpu, probed the
half-initialised GPU and hung — the "host stops answering on bind" failure the
akandr rebind-recovery logs describe. Fixed (`7115036`): the fallback now names
`Linux-no-amdgpu`.

Prime suspects for the wedge itself, all three introduced in this cycle and all
untested on silicon: arming `CP_PQ_WPTR_POLL_CNTL1`, strobing
`CP_HQD_EOP_RPTR.INIT_FETCHER`, and enabling the doorbell logic. The **next cycle
is instrumented to name it**: markers `0x8e7` (before doorbell enable), `0x8e8`
(before poller arm), `0x8e9` (before EOP fetcher), `0x8ea` (before
`CP_HQD_ACTIVE`). The last marker on disk is the step that wedged.

Note the ucode streaming in stages 6–8 is **not** a suspect: cycle 4 ran exactly
that code and returned cleanly with a live MEC.
