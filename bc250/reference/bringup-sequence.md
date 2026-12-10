# The gfx1013 bare-metal bring-up sequence — corrected

This supersedes the earlier "PSP autoload / LOAD_TOC" description. It is the order
the **kernel actually uses on this part**, with the value each register should
hold and the live observation that confirms it. Register offsets and field
meanings: `linux-ground-truth/`.

Evidence tags: **(V)** measured on this board, **(S)** from kernel source,
**(?)** open.

---

## 0. What the platform leaves us

| fact | value | how we know |
|---|---|---|
| PSP sOS already running | `C2PMSG_64 = 0x80000000` fresh after boot | (V) our image, cold |
| sOS sign of life | `C2PMSG_81 != 0` (live: `0x002b5e06`) | (V) — same test as `psp_v11_0_is_sos_alive()` |
| RLC in ROM code | `RLC_CNTL=0`, `RLC_GPM_STAT=0x00f40016` (`[22]=1`) | (V) cold |
| CP halted, microcode *not* yet loaded | `CP_ME_CNTL=0x15000000`, `CP_MEC_CNTL=0x50000000` | (V) cold |
| VM context block alive but disabled | `GCVM_CONTEXT0_CNTL=0x007ffe80` (`ENABLE_CONTEXT=0`) | (V) cold |
| CU fuse | `CC_GC_SHADER_ARRAY_CONFIG=0xfff80000` = 24 CU | (V) cold |
| TMR | 4 MiB at `0xf41f800000` | (S) `psp_live_state` capture; (V) the same address is accepted |

The GPU is **not** in a "must load everything" state: it is in a state where the
PSP owns the microcode loading and the CP/RLC are halted.

## 1. PSP: mailbox probe (read-only)

Read `MP0_SMN_C2PMSG_64` (`0x16080`), expect bit 31 set. Read
`MP0_SMN_C2PMSG_81` (`0x16091`), expect non-zero. Nothing else. A wrong value here
means the PSP is in bootloader mode and every later step will fail with a silent
timeout, so it is worth a marker of its own.

## 2. PSP: GPCOM ring creation  **(V)**

```
C2PMSG_69 = ring_gpu_addr_lo        # MUST be below the firmware's 512 MiB GART
C2PMSG_70 = ring_gpu_addr_hi
C2PMSG_71 = ring_size_bytes
C2PMSG_64 = 2 << 16                 # PSP_RING_TYPE__KM
wait (C2PMSG_64 & 0x8000ffff) == 0x80000000
```

Source: `psp_v11_0_ring_create()`.

Measured: a ring at `0x1FFFD000` works (fence written, `resp.status == 0`); a ring
at 6.4 GiB is **accepted and then silently ignored** — no fence, no error. So the
address rule is a hard requirement, not a preference.

## 3. PSP: `SETUP_TMR`  **(V)**

```
virt_phy_addr = 1
system_phy_addr = 0xf41f800000      # 1 MiB aligned; PSR_TMR_ALIGNMENT
size            = 0x400000
```

Source: `psp_prep_tmr_cmd_buf()`. Two fields the first version omitted
(`virt_phy_addr`, `system_phy_addr`) and one alignment mistake (page-aligned
instead of 1 MiB); either can make the PSP place the IP images at the wrong TMR
base, which presents as a `LOAD_IP_FW` bus wedge.

## 4. PSP: `LOAD_IP_FW` × 10, in the kernel's order  **(V)**

`SDMA0, SDMA1, CP_CE, CP_PFP, CP_ME, CP_MEC1, CP_MEC1_JT, CP_MEC2, CP_MEC2_JT, RLC_G`

The whole list is in `reference/psp-kernel-trace-2026-12-09.txt` with the GART
addresses the PSP assigns. Our image sends eight of the ten: no `CP_MEC2` /
`CP_MEC2_JT`, because the container has no `mec2` blob (the kernel gets one
through the `mec2 -> mec` symlink) and the MEC1 pipes cover compute.

**What is *not* sent: `LOAD_TOC (0x20)` and `AUTOLOAD_RLC (0x21)`.** `psp_v11_0_8`
sets `autoload_supported = false` and its funcs table has no `init_microcode`, so
there is no SOS, no TOC, and no autoload. Both were tried on silicon and both are
wrong: `AUTOLOAD_RLC` was refused outright (`0xf037`). Do not re-add them.

## 5. RLC: stop → CG/PG off → SPM vmid → start  **(V)**

```
RLC_CNTL           = 0        (RMW: only bit 0; do not write a constant)
RLC_CGCG_CGLS_CTRL = 0
RLC_PG_CNTL        = 0
RLC_SPM_MC_CNTL    = 0xf
RLC_PG_CNTL[23]    = 1        (no SMU handshake - this board has no SMU IP block)
RLC_CNTL[0]        = 1
```

Source: `gfx_v10_0_rlc_resume()` (else branch) + `gfx_v10_0_rlc_start()`.

**Success criterion (V):** `RLC_GPM_STAT` (`0x0ee6e`) bit 22
(`RLC_EXEC_ROM_CODE`) = **0**. Our image reads `0x00b40016`, identical to the
working Linux GPU; cold it is `0x00f40016`.

**Not a success criterion:** `RLC_RLCS_BOOTLOAD_STATUS` — it is `0` on a working
GPU too, so the old "wait for BOOTLOAD_COMPLETE" stage could never pass.

`init_csb` (the clear-state buffer, `RLC_CSIB_ADDR_LO/HI`, `RLC_CSIB_LENGTH`) is
in the kernel's order and is **skipped** by us; live it holds
`0x1ffeb000/0xf4/0x3b5`. The RLC runs without it (V) — unknown whether queue
preemption or a shader fault needs it, since we have never had a running queue.

## 6. GPUVM: page tables + context 0 enable  **(V for the values, H for the order)**

The kernel brings GMC up **before** GFX (`gfx_v10_0` is initialised after
`gmc_v10_0` in the IP block table, and the board's own probe log prints that
order). Ours currently runs this *after* the CP microcode (see §7), which is the
one ordering difference worth fixing.

```
write PTEs   (VALID|SYSTEM|SNOOPED|READABLE|WRITEABLE, MTYPE=CC at bit 48)
GCVM_CONTEXT0_PAGE_TABLE_BASE_ADDR_LO32 = pdb | 1     <- PTE VALID bit
GCVM_CONTEXT0_PAGE_TABLE_BASE_ADDR_HI32 = pdb >> 32
GCVM_CONTEXT0_CNTL = 0x007ffe01                       <- ENABLE_CONTEXT, depth 0
GCVM_INVALIDATE_ENG0_REQ = 0x00f80000 | (1 << vmid)
```

Live confirmation: `GCVM_CONTEXT0_CNTL=0x007ffe01`, PT base `0x6fe00001`,
`GCVM_INVALIDATE_ENG0_REQ=0x00f80040` (same bit pattern, vmid 6 left over from
amdgpu's own flush). The ACK is per-VMID and sticky — wait on `ack & (1 << vmid)`,
never on the whole register, and do the dummy `REQ` read first (pre-10.3
workaround). Full detail: `linux-ground-truth/gpuvm.md`.

## 7. CP: microcode, context, enable  — **the open question**

What amdgpu does **in PSP mode** (S): `gfx_v10_0_cp_resume()` calls
`gfx_v10_0_cp_gfx_load_microcode()` / `cp_compute_load_microcode()` **only** when
`load_type != AMDGPU_FW_LOAD_PSP`. On this board `load_type == PSP`, so the kernel
never touches `CP_*_UCODE_*`; the images arrive via `LOAD_IP_FW` (plus whatever the
RLC does with them).

What our driver does (V on silicon — it completes, no failure reported): stages
6-8 load PFP, CE, MEC1 and MEC2 ourselves: IC invalidate → `CP_*_IC_BASE_CNTL`
(`ADDRESS_CLAMP=1`, `EXE_DISABLE=0`, `CACHE_POLICY=0`, `VMID=0`) →
`CP_*_IC_BASE_LO/HI = our copy in system RAM` → jump table into
`CP_*_UCODE_ADDR/DATA` → `UCODE_ADDR = fw_version`.

Two risks in that, both new here:

1. **The IC fetch address is a GPU VA** (`CP_PFP_IC_BASE_CNTL.VMID=0` selects
   VMID 0), and we point it at a system-RAM copy *before* GPUVM context 0 is
   enabled (§6). amdgpu can never hit this because GMC is up first. If the MEC
   misbehaves at stage 8, this is the first thing to check — and the reason the
   MEC "block does not answer" hypothesis deserves a second look.
2. Re-loading what `LOAD_IP_FW` already loaded is redundant at best. The safe
   experiment is **one cycle with stages 6-8 disabled** now that everything else
   is known-good: if the MEC block answers and the queue loads, the PSP's load was
   sufficient and stages 6-8 should go.

Then, regardless of which of those wins:

```
CP_MAX_CONTEXT = 7        (already 7 cold — confirmation, not a step)
CP_DEVICE_ID   = 1        (already 1 live)
CP_ME_CNTL   RMW: ME_HALT=0, PFP_HALT=0, CE_HALT=0
poll CP_STAT == 0
CP_MEC_CNTL = 0           (whole-register write: clear ME1/ME2 halt + pipe resets)
```

`GRBM_CNTL.READ_TIMEOUT = 0xff` must be written **before** this: with the reset
value 0 a CP read never times out, and a stalled read wedges the board (the
platform watchdog is a no-op — only a power cycle recovers).

## 8. Queue: MQD → HQD window → arm → activate  **(V for the shape, ? for the wake path)**

Order (from `kgd_hqd_load()`, which is the path that matches our doorbell-free
intent):

```
GRBM_GFX_CNTL = (vmid<<4) | (me<<2) | pipe | (queue<<8)   # ME 1, pipe 0, queue 0
write CP_MQD_BASE_ADDR .. CP_HQD_PQ_WPTR_HI   (56 dwords, MQD+0x200)
CP_HQD_PQ_DOORBELL_CONTROL.DOORBELL_EN = 1    # kernel forces this before the poll
CP_HQD_PQ_WPTR_POLL_ADDR/HI = GPU VA of the wptr word
CP_PQ_WPTR_POLL_CNTL1 = queue mask            # bit pipe*num_queue_per_pipe + queue
CP_HQD_EOP_RPTR |= INIT_FETCHER(31)           # start the EOP fetcher
CP_HQD_ACTIVE = 1                             # last
GRBM_GFX_CNTL = 0                             # deselect
```

What the live queue shows for the fields we can compare: all of
`linux-ground-truth/hqd-aql.md`'s table — `ACTIVE=1`, `QUANTUM=0x111`,
`IB_CONTROL=0x00300000`, `MQD_CONTROL=0x100`, `EOP_CONTROL=8`,
`PERSISTENT_STATE=0x0be05301`, `PQ_DOORBELL_CONTROL=0xe0000018`.

### The submit is where the reference and our driver disagree most

`gfx_v10_0_ring_set_wptr_compute()` says, in kernel source: a MEC ring **requires
a doorbell** (`dev_warn_once("%s requires doorbell!")` and *no* write otherwise).
The MMIO `CP_RB0_WPTR` fallback exists only for the GFX ring. We submit by writing
`CP_HQD_PQ_WPTR_LO/HI` over MMIO — nothing in amdgpu does that for a MEC queue.

So the M2 gate has two independent candidates, and they should be tested in this
order because the first needs no new address space:

1. **Arm the wptr poller.** `CP_HQD_PQ_WPTR_POLL_ADDR` already points at our
   wptr word; add `CP_PQ_WPTR_POLL_CNTL = EN[31] | PERIOD`, keep
   `CP_PQ_WPTR_POLL_CNTL1` = queue mask, and make a submit a *memory* write plus
   a `sfence`. `POLL_ACTIVE[30]` then reports whether a poll is in flight — a
   direct observation, not a guess.
2. **Real doorbell.** Map BAR2 (2 MiB at `0xd0000000`), set
   `DOORBELL_OFFSET`, `CP_MEC_DOORBELL_RANGE_LOWER/UPPER` (`0x0305c`/`0x0305d`,
   in *bytes*: `index*2 << 2`), `CP_PQ_STATUS.DOORBELL_ENABLE=1`, then write the
   wptr to the doorbell page.

Both need the wptr in **64-byte units** for an AQL queue (`wptr_shift = 4`).

And one field-level difference worth a single test if the queue activates but never
fetches: `CP_HQD_PQ_CONTROL.RPTR_BLOCK_SIZE` is **5** in KFD's builder but **9** on
the live working queue. One boot, one constant.

## 9. The M2 gate

One AQL packet, `kernel_object = image_va + desc_off`, kernarg holding the result
GPU VA, poison the result buffer, submit, bounded wait on the completion signal,
read back, compare against `0x324D403035324342` ("BC250@M2"). Everything the GPU
touches — image, kernargs, ring, EOP, rptr report, MQD, result — must be in the
GPUVM page table with the SYSTEM bit.

If the completion never fires, the diagnostic order is in
`linux-ground-truth/hqd-aql.md` §"What to check when the queue is dead", and it
starts with `CP_HQD_ERROR` rather than with the doorbell.

---

## Where the driver deliberately differs from the reference, and why

| deviation | reason | still right? |
|---|---|---|
| no `LOAD_TOC`/`AUTOLOAD_RLC` | `autoload_supported=false`, no SOS/TOC on this part; `AUTOLOAD_RLC` rejected `0xf037` on silicon | **(V) yes** |
| no `init_csb` | RLC runs without it (V); no CSB data staged yet | open until a queue preempts or faults |
| `RLC_PG_CNTL[23]=1` before start | no SMU IP block exists on this board | **(S) yes** — matches `rlc_smu_handshake_cntl(adev,false)` |
| stages 6-8 run in PSP mode | MEC block appeared dead without them | **open** — the PSP already loaded the images; §7 |
| `SH_MEM_BASES` left alone for vmid 0 | matches `constants_init`'s `if (i != 0)`; live vmid 0 = 0 | **(V) yes** |
| doorbell-less submit | our own construction; see §8 | **suspected wrong (S)** |
| `CP_HQD_ACTIVE` written last | `kgd_hqd_load` does; a half-programmed descriptor must not be activated | **(S) yes** |
| `CP_MQD_BASE_ADDR` written without `& 0xfffffffc` | `kiq_init_register` masks it, `kgd_hqd_load` copies the MQD field verbatim (already aligned) | fine |
| engine-0 TLB invalidate | simple; the kernel uses engine 17 for CPU-side GART flushes | fine, but a stale engine-0 ACK is a real hazard |

## Test order for the next hardware cycles

1. **One cycle, stages 6-8 off.** Distinguishes "PSP already loaded the CP" from
   "we must load it". Cheap, and it answers §7.
2. **If the MEC answers: the wptr poller** (`CP_PQ_WPTR_POLL_CNTL.EN`) before
   touching BAR2. Watch `POLL_ACTIVE` and `CP_HQD_PQ_RPTR`.
3. **If RPTR still never moves: `RPTR_BLOCK_SIZE = 9`.**
4. **Only then: a real doorbell** (BAR2 + ranges + `CP_PQ_STATUS`).
5. **If the CP reports an error**: `CP_HQD_ERROR` first — `PQ_UTCL1_ERROR` means
   the ring's VA is not mapped for the VMID, i.e. a GPUVM problem, not a CP one.
