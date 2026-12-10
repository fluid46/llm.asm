# BC-250 board cycle plan — written 2026-12-09 (offline, board powered down)

This is the operating plan for the hardware cycles that follow. It assumes the
tree at `e49dbfb` (`bc250-gfx1013`), merged with upstream `6d37993`.

Everything below marked **[V]** is measured on this board or read from the
kernel/amdgpu source. **[H]** is host-verified only. **[?]** is unverified.

---

## 0. Where the port actually is

| stage | what | state |
|---|---|---|
| 0 | PSP mailbox probe | **[V]** sOS answers (`C2PMSG_64 = 0x80000000`) |
| 1 | 40 CU unlock | **[V]** `CC 0xfff80000 -> 0xffe00000`, `SPI 0x1f` |
| 3 | PSP `SETUP_TMR` | **[V]** accepted; TMR `0xf41f800000`, 4 MiB, `virt_phy_addr=1` |
| 3 | PSP `LOAD_IP_FW` ×8 | **[V]** SDMA0, SDMA1, CP_CE, CP_PFP, CP_ME, CP_MEC1, MEC1_JT, RLC_G (the kernel sends ten; it also has MEC2/MEC2_JT, which this container lacks — see `reference/linux-ground-truth/psp.md`) |
| 3 | RLC start | **[V]** `RLC_CNTL[0]=1`, `RLC_GPM_STAT=0x00b40016` (`[22]=0`) |
| 6–8 | CP PFP/CE/MEC ucode | **[V]** stages passed (no failure reported) |
| 10 | CP enable | **[V]** `CP_STAT=0`, `CP_MEC_CNTL` unhalted, `GRBM_STATUS` has no CP_BUSY |
| 10b | GPUVM identity-map | **[V]** was the failure point (`0xf014`) — cause now identified as a bug in our code, fix unconfirmed |
| 11 | GPUVM attach | **[?]** never reached |
| 12 | AQL queue (MQD + HQD load) | **[?]** never reached |
| M2 | one AQL kernel + DMA readback | **[?]** not attempted |

**The single most important correction from the last session:** the stage-`0x14`
failure was *our* bug — a diagnostic marker inserted inside the map loop called
`amd_boot_marker`, which does ESP file I/O and clobbers `rsi`/`rcx`, so the VA
and length handed to `amd_gpuvm_map_range` were garbage. The "failing VA
`0x187a00000`" reported by `\LLMFAIL.DAT` was therefore not trustworthy. That bug
was introduced and then fixed in the same session.

---

## 1. Bugs found by this audit round (all fixed, all host-verified)

| # | bug | how it showed / evidence |
|---|---|---|
| 1 | `amd_boot_marker` tested `rax` after `call hex`/`nl` (which clobber it) | ESP Open failures were silently ignored |
| 2 | `rep movsd` ran with `rdi` = the marker id | firmware copy faulted; markers `0x8ec` then silence |
| 3 | `add rsi, qword [rsp+24]` pulled `ucode_crc` (+28) into the source pointer | `LOAD_IP_FW` source `~0x76a26100_...` |
| 4 | bring-up pool was 512 KiB but `driver_alloc` reserves a **2 MiB-aligned size** | **all four queue allocations returned 0** (MQD/ring/EOP/rptr = VA 0) |
| 5 | `GCVM_CONTEXT0_CNTL` was `ENABLE \| (3<<1)` — invented | working GPU holds `0x007ffe01` (depth **0**, blocksize 0, retries, all protection interrupts) |
| 6 | marker inside the map loop clobbered `rsi`/`rcx` | stage `0x14`; the cause of the misleading VA |
| 7 | `amd_hqd_load`'s return was ignored (invalidate overwrote `eax`) | a failed queue load reported success |
| 8 | **every MQD offset was 4 bytes low** (HQD window `0x1fc` vs `0x200`) | struct walk + register block `0x1fa9..0x1fe0` maps 1:1 onto MQD `0x200..0x2dc` |
| 9 | AQL write pointer written as a dword offset | KFD `wptr_shift=4` for AQL: the field counts 64-byte packets |
| 10 | `CP_HQD_ACTIVE` written as field 2 of the block | amdgpu enables the queue **last**; we activated a half-programmed descriptor |
| 11 | stage 10b mapped system RAM with aperture 0 (VRAM) | `gmc_v10_0_get_vm_pde` only runs `vram_mc2pa()` for non-SYSTEM mappings; system pages need the S bit |
| 13 | `amd_gpuvm_map` rejected **identical** remaps | two firmware ranges sharing a 4 KiB page failed the whole bring-up; reproduced the board's `0x14` on the host. Conflicts still rejected |
| 14 | TLB invalidate never cleared the sticky ACK | the 2nd invalidate in a bring-up (stage 11 then 12) short-circuited and left the MEC on stale translations |
| 15 | MTYPE encoded at bit 57 (gfx9 VG10) instead of bit 48 (gfx10 NV10) | every PTE was `MTYPE_NC` instead of `CC`, and `2<<57` also set bit 58 = `NOALLOC` |
| 12 | `.amdhsa_kernarg_size 0` on all four kernels | code reads through `s[0:1]` up to `0x1C`/`0x20` |

Regression guards added so these cannot silently return:
`test_mqd_offsets` (33 offsets + the 56-register window), `test_queue_pool`,
`test_pfn_mask` (map+walk of a 6.2 GiB identity VA), the bisect-switch assertions
in `test_bringup`, and simulator marker stubs that clobber `rdi/rsi/rcx/rdx/rax`
exactly like the real one.

---

## 2. Open gaps, ranked by what blocks the M2 gate

1. **M2 buffers are not mapped.** Stage 10b maps firmware blobs, MQD, ring, EOP
   and rptr report — but not the kernel image, the kernarg segment or the result
   buffer. Without those in the GPUVM page table the GPU cannot fetch the
   descriptor or write the result.
2. **`SH_MEM_CONFIG` / `SH_MEM_BASES` are never programmed** (grep: zero hits).
   `gfx_v10_0_constants_init` writes both for **every** VMID before any dispatch.
   Values **[V]**: `SH_MEM_CONFIG = 0xC00C`
   (`ADDRESS_MODE_64=0<<0`, `ALIGNMENT_MODE_UNALIGNED=3<<2`,
   `RETRY_MODE_ALL=0<<12`, `INITIAL_INST_PREFETCH=3<<14`) and
   `SH_MEM_BASES = 0x60006000`. Select the VMID with `GRBM_GFX_CNTL`
   (`0x0dc2`, `VMID` at bit 4 → the whole value is 0 for VMID 0).
   Registers: `SH_MEM_BASES = 0x1260+0x10aa`, `SH_MEM_CONFIG = 0x1260+0x10ad`.
3. **`AMD_AQL_GROUP_SIZE` is hardcoded to 0** in `amd_aql_dispatch`, so any
   kernel with LDS (`k_gemv_q8_0` needs 256 B) cannot run. Needs a parameter.
4. **CSB (clear-state buffer) is never programmed** — `RLC_CSIB_*` read 0 cold
   and the bring-up skips `init_csb`. RLC is running without it **[V]**; unknown
   whether queue preemption or a fault needs it.
5. **CP_MEC2 is not loaded.** The container has no `mec2` blob (the kernel's
   container has one). Probably unnecessary — the MEC1 pipes cover compute — but
   unverified.
6. **No KIQ ring.** amdgpu brings up KIQ before KCQ. On gfx10 queues are loaded
   directly through the HQD registers, so this is *probably* fine, but it is the
   largest structural difference from the reference.
7. **Doorbell-less submit is unverified.** `amd_aql_setup` passes queue mask 0
   (no CP wptr poller) and `amd_aql_submit` writes `CP_HQD_PQ_WPTR_LO` directly.
   If the MEC ignores that, the fallback is a real doorbell in BAR2.

---

## 3. Definition of the M2 gate

One AQL kernel dispatched from our own code, with the result read back by the CPU:

- [x] kernel image staged and **mapped** at a 4 KiB-aligned GPU VA **[H]**
- [x] kernarg segment built (GPU VAs of the operands) and mapped **[H]**
- [x] result buffer mapped, poisoned with a known pattern before dispatch **[H]**
- [x] `SH_MEM_CONFIG`/`SH_MEM_BASES` programmed for VMID 0 **[H]**, **[V]** values
- [x] AQL packet: `kernel_object = img_va + <k>.desc_off` (**[V]** the packer
      emits real amdhsa descriptors: `k_swiglu desc=0x13c0 code=0x2500+0x94`)
- [x] submit, then poll the completion signal with a bounded timeout **[H]**
- [x] read back, compare, and encode the verdict in a marker (`0x8f9` + payload) **[H]**
- [ ] **on silicon** — that is cycle C

---

## 4. Cycle plan

Each cycle is one deploy + one boot. **Always run with the bisect switch for the
stage you are testing** — that is what makes a cycle informative instead of a
wedge. The TCO watchdog resets the board ~90 s after a hang; the fallback boot is
now the amdgpu-free entry, so recovery does not depend on amdgpu probing a
half-initialised GPU.

### Cycle A — confirm 10b + 11 (stop after 11)

| | |
|---|---|
| ESP | `\LLMSTOP11` present; nothing else changed |
| deploy | `BOOTX64_AMD.EFI` `473e470a…`, `AMD_FW.BIN` unchanged, `KERNELS.BIN` `953ecdfa…` |
| expect | marker `0xf06b` (`0x6b` = stopped after stage 11), fast return (~30–45 s) |
| meaning | GPUVM map of firmware + queue structures **and** `GCVM_CONTEXT0` attach both succeeded |

Decision tree:
- `0xf06b` → go to Cycle B.
- `0xf014` → the map still fails. Read `\LLMFAIL.DAT`: if the VA is now a
  plausible blob address, dump the descriptor state (arena CPU/GPU base, capacity,
  next page) with a new marker and check capacity/budget; if the VA is garbage,
  a register is still being clobbered around a marker.
- `0xf00b` → `GCVM_INVALIDATE_ENG0_ACK` never set. Compare against the reference
  `GCVM_INVALIDATE_ENG0_REQ/ACK` values in `amdgpu-postinit.json`.
- wedge / TCO reset → read the marker, then use the fine markers `0x8e1/0x8e3`
  (`amd_psp_submit`) and `0x8b*/0x8c*` to locate the exact MMIO that stalled.

### Cycle B — confirm the queue load (stop after 12)

| | |
|---|---|
| ESP | `\LLMSTOP12` present |
| expect | marker `0xf06c` |
| meaning | MQD built, HQD window loaded, `CP_HQD_ACTIVE` accepted, VMID invalidated |

Decision tree:
- `0xf06c` → go to Cycle C.
- `0xf00c` → `amd_aql_setup` failed; the new `hqd_load` return check tells us it
  was the HQD load. Dump `CP_HQD_ACTIVE`, `CP_HQD_PQ_BASE_LO/HI`,
  `CP_HQD_PQ_CONTROL`, `CP_MEC_CNTL` and compare with the MQD fields.
- wedge → the HQD block write stalled. The block is 56 sequential `WREG32`s in
  segment 0; the stall would name itself via markers placed every 8 registers.

### Cycle C — the M2 smoke kernel

**The code for this cycle is written** (commit `af36115`), so this is a deploy
and one boot, not a coding task:

1. `k_smoke` in `kernels_gfx1013.s` **[H]** — one `u64 out_va` argument, stores
   `0x324D403035324342` ("BC250@M2"), `s_endpgm`. 9 instructions, no LDS. In the
   packed image: `desc_off=0x1500`, `code_off=0x2b00`, `code_size=52`,
   `kernarg_size=8`. Verified by `make verify`.
2. `amd_m2.asm` **[H]** — the gate, behind `\LLMM2`: image into GPU memory,
   kernarg/result/completion allocated, all four mapped with the SYSTEM
   aperture, `SH_MEM_*` for the VMID, AQL packet with
   `kernel_object = img_va + desc_off`, submit, **bounded** wait on the
   completion signal, readback, verdict. Failure codes go to `\LLMFAIL.DAT`
   (image/karg/result/completion alloc, each mapping, lookup, dispatch, timeout,
   magic mismatch) and the value read back goes to marker `0x8f9` either way.
3. `amd_kern_find` looks the kernel up **by name**, so a repack cannot silently
   dispatch the wrong descriptor. Unit-tested, including the absent-name case.

| | |
|---|---|
| ESP | `\LLMSTOP12` **removed**, `\LLMM2` **present**, `KERNELS.BIN` = the 5-kernel pack (`953ecdfa…`) |
| expect | marker `0x8f9` with payload `0x324D403035324342`, and no `\LLMFAIL.DAT` |
| meaning | **M2 gate met**: the GPU executed our kernel with no OS |

Decision tree:
- magic matches → M2 done; record it in `RESEARCH.md`, then move to the real
  kernels (`k_swiglu`), then to GGUF → tokens.
- completion signal never fires → the queue is not being consumed: check
  `CP_HQD_PQ_RPTR` advanced (the MEC writes it), then try a real doorbell.
- GPU hangs → the shader faulted: check `SH_MEM_*`, the PTE flags (S bit!),
  and whether the descriptor VA was mapped.

### Cycle D+ — after M2

- `k_swiglu` on real tensors, then `k_gemv_q8_0` (needs the LDS size fix), then
  the token loop and GGUF streaming.
- Then the remaining gates in `ACCEPTANCE.md` (G2 full inference, G3 TUI, G4
  memory budget).

---

## 4b. Memory window: the number the project actually depends on

The docs used to say the board exposes "512 MiB VRAM + ~7.4 GiB GTT", which reads
like an ~8 GiB machine. It is not - see `RESEARCH.md` §0b. The four numbers are:
16 GB shared GDDR6 (hardware); 15.5 GB of RAM to the OS; 512 MiB "VRAM" from the
**BIOS UMA split**; 7600 MiB GTT *pool* because `amdgpu.gttsize=-1` means half of
RAM; and a **512 MiB GART aperture** because `amdgpu.gart_size=-1` is the gfx10
default. `amdgpu_gtt_mgr_init()` sizes its allocator from the aperture, so on
stock defaults the GPU addresses ~511.5 MiB - the 7.6 GiB is accounting.

**What matters for us:** we build the page tables, so our GPUVM window is our
choice. The ~512 MiB ceiling we hit with the PSP is the *firmware's* GART (why
`amd_lowmem.asm` keeps PSP buffers below it), not a limit on our mappings.

But "we can map high memory" is an assumption, not a measurement. G4 (13-14 GiB
of model memory) rests entirely on it, so it should be proven early, with the
same one-kernel machinery as the M2 gate:

### Cycle E - high-memory reachability (after M2 passes)

1. Allocate a result buffer **above 512 MiB** - not through `amd_alloc_low`
   (which is capped at the aperture), but through a plain `AllocatePages` whose
   returned address is checked to be > `0x20000000`.
2. Map it with our own GPUVM page table (`SYSTEM` aperture) at its own PA.
3. Run `k_smoke` with that buffer as `out_va` and read it back on the CPU.
4. Also do the same at the *top* of RAM (e.g. ~12 GiB in) to catch any address
   decoder / aperture boundary the hardware imposes above 4 GiB.

Pass means the GPU wrote the magic at an address the firmware's GART cannot reach,
which is the evidence the memory budget gate needs. Fail means our GPUVM window is
really bounded, and the model plan has to change - better to learn that with a
9-instruction kernel than three phases later.

The expected failure mode if it is bounded: `LOAD_IP_FW`-style silence on the
mapping, or the kernel writing nothing (completion fires, magic absent), which
`amd_m2_run` already reports as `M2_FAIL_MAGIC` with the observed value.

## 4c. GPU memory capacity: it is the arena size, not the page-table format

The first version of this section said the driver could address "about 120 MiB"
and that 2 MiB blocks were required to fix it. **That was wrong**: the ceiling is
the 64-page arena chosen for bring-up, not anything architectural. Measured on the
host (`/tmp` bench, 1 GiB identity map through the real `amd_gpuvm_map_range`):

| span mapped | page tables consumed | populate time |
|---|---|---|
| 1 GiB | 516 pages = 2.0 MiB | **2 ms** |
| 12 GiB | 6159 pages = 24.1 MiB | ~24 ms |
| 16 GiB | 8210 pages = 32.05 MiB | ~32 ms |

Cost model with 4 KiB leaves: `root 1 + L1 1 + L2 (one per 1 GiB) + L3 (one per
2 MiB of span)`, i.e. **one 4 KiB page of page table per 2 MiB of GPU address
space**. Pinned by `test_gpuvm_capacity`, which maps 64 MiB and asserts exactly 35
arena pages, then proves a 128 MiB request overflows a 64-page arena cleanly.

So using the whole card needs **no new PTE machinery at all** - only:

1. Allocate the arena from the memory map instead of the hardcoded 64 pages:
   for a 12 GiB pool that is 6159 pages = 24 MiB, ~0.16% of RAM.
2. Allocate the *data* pool at the size we actually want (today it is 12 MiB and
   exists only for queue structures); `AllocatePages` for ~12 GiB, checked
   against `EndOfDxefiMemoryMap`.
3. Identity-map the pool once at boot (VA == PA, so no VA allocator is needed at
   all) - ~24 ms of PTE stores.

Where 2 MiB blocks still earn their place is **TLB reach, not capacity**: with
4 KiB pages a few-thousand-entry L2 TLB covers ~8-16 MiB, while 2 MiB blocks give
512x that, so a 12 GiB weight stream would thrash with pages and not with blocks.
That is a performance item with a measurable payoff, and it is only worth
verifying once inference actually runs - not a precondition for using the card.

Two further cheap wins, once the pool is large:

* the identity map can be filled in bulk (`rep stosq` per leaf table with
  sequential PFNs) instead of one `amd_gpuvm_map` call per page - ~10-30x faster,
  though 32 ms at boot may not be worth the code;
* map lazily: only map the pool extent actually handed out, so a boot that uses
  less memory pays less.

Order of work: (1) and (2) after Cycle E confirms high memory is reachable at all,
(3) blocks after inference runs and shows TLB pressure.

## 5. Risk controls

- **One change per cycle**, and the bisect switch set one stage below the change.
- **Never deploy without the TCO armed** — it is armed at image entry and around
  the bring-up; a wedge costs ~90 s, not a power cycle.
- **Read the marker before anything else**; `\LLMBOOT.DAT` holds only the last
  write, so distinct codes matter more than payloads that get overwritten.
  `\LLMFAIL.DAT` exists precisely because the final stage marker overwrote the
  first attempt at reporting a value.
- **Suspect the harness before the hardware.** Six of the twelve bugs above were
  ours, and two of them were introduced by diagnostics added in the same session.
  Any new marker must preserve `rdi/rsi/rcx/rdx/rax`, and the simulator now
  enforces that.
