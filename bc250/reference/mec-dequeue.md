# MEC dequeue-before-load — the exact sequence, and why

**Context:** our bare-metal bring-up loads an AQL queue onto ME1/pipe0/queue0
(vmid 0) — the same slot a Linux boot's amdgpu/KFD last programmed before our
image runs. The symptom: `CP_HQD_ACTIVE=1`, `CP_HQD_ERROR=0`, the WPTR write
lands, but `CP_HQD_PQ_RPTR` never moves — the MEC never fetches.

**Why it happens:** `amdgpu-wddm` M44/M58 measured exactly this on the same
silicon (BC-250 / Cyan Skillfish, gfx1013): the MEC keeps a queue's fetch state
(ring base + read pointer) **outside** the `CP_HQD_*` registers, across a halt.
Writing `CP_HQD_ACTIVE = 0` while the engine is halted does not take the queue
down; on un-halt it resumes fetching the old ring (a second bring-up faulted
with a UTCL2 VMID 0 read fault at the first run's KIQ ring address + read
pointer — an address no register write in either run named). The fix: take the
queue back from the MEC **while the MEC still runs**, i.e. before halting it or
reprogramming it — a dequeue request, then wait for `CP_HQD_ACTIVE` to clear.

## The dequeue sequence (in order)

Source: `D-Ogi/amdgpu-wddm`, `driver/shim/bc250_gfx.c`, `bc250_kiq_dequeue()`
— the handshake itself is upstream amdgpu's, from `kgd_hqd_destroy()`
(`amdgpu_amdkfd_gfx_v10.c:606-619`) and the active branch of
`gfx_v10_0_kiq_init_register()` (`gfx_v10_0.c:7031-7041`). What the WDDM driver
adds is only *where* it is called: between the client-queue unmap and the MEC
halt, while the engine can still answer.

Registers (gf10 GC block, `BASE_IDX 0`; absolute = `0x1260` + local offset,
matching `kernel_refs/gc_10_1_0_offset.h`):
- `CP_HQD_DEQUEUE_REQUEST` — local `0x1fc1` (absolute `0x3221`). Bit 0 =
  `DEQUEUE_REQ` (DRAIN_PIPE). Bit 4 = `IQ_REQ_PEND` (read-only status).
- `CP_HQD_ACTIVE` — local `0x1fab` (absolute `0x321b`). Bit 0 = queue active.

```
1. Select the queue with GRBM_GFX_CNTL (MEID[3:2], PIPEID[1:0],
   VMID[7:4], QUEUEID[15:8]) — the SAME selection the later amd_hqd_load uses.
   CP_HQD_* are a per-queue register file: under any other selection the
   dequeue write lands on another queue and ours keeps fetching.
   (The WDDM driver selects me2/pipe1/queue0 for its KIQ; ours selects our slot.)

2. If CP_HQD_ACTIVE bit 0 is set:
     a. Write CP_HQD_DEQUEUE_REQUEST = 1   (DRAIN_PIPE)
     b. Poll CP_HQD_ACTIVE bit 0 until the MEC clears it.
        BOUNDED: one microsecond per iteration, budget = usec_timeout;
        on timeout record the failure but do not stop the teardown.
     c. Write CP_HQD_DEQUEUE_REQUEST = 0   (restore; a left-over request would
        sit pending at the next activation)
   If CP_HQD_ACTIVE was already clear, nothing is written — success.

3. (WDDM teardown only, not part of our bring-up fix: once dequeued it also
   zeroes CP_HQD_PQ_DOORBELL_CONTROL, CP_HQD_PQ_RPTR, CP_HQD_PQ_WPTR_LO/HI.
   amd_hqd_load overwrites the whole 56-register block anyway, so our bare-metal
   dequeue is steps 1-2 only.)
```

**The C source (bc250_kiq_dequeue):**

```c
static int bc250_kiq_dequeue(struct amdgpu_device *adev)
{
	struct amdgpu_ring *ring = &adev->gfx.kiq[0].ring;
	u32 j;
	int r = 0;

	if (ring->ring == NULL)
		return BC250_EINVAL;

	nv_grbm_select(adev, ring->me, ring->pipe, ring->queue, 0);

	if (RREG32_SOC15(GC, 0, mmCP_HQD_ACTIVE) & 1) {
		WREG32_SOC15(GC, 0, mmCP_HQD_DEQUEUE_REQUEST, 1);

		for (j = 0; ; j++) {
			if (!(RREG32_SOC15(GC, 0, mmCP_HQD_ACTIVE) & 1))
				break;
			if (j >= adev->usec_timeout) {
				r = BC250_ETIME;
				break;
			}
			bc250_shim_udelay(1);
		}
		WREG32_SOC15(GC, 0, mmCP_HQD_DEQUEUE_REQUEST, 0);
	}

	WREG32_SOC15(GC, 0, mmCP_HQD_PQ_DOORBELL_CONTROL, 0);
	WREG32_SOC15(GC, 0, mmCP_HQD_PQ_RPTR, 0);
	WREG32_SOC15(GC, 0, mmCP_HQD_PQ_WPTR_LO, 0);
	WREG32_SOC15(GC, 0, mmCP_HQD_PQ_WPTR_HI, 0);

	nv_grbm_select(adev, 0, 0, 0, 0);
	return r;
}
```

**Why this is our symptom:** our queue slot (ME1/pipe0/queue0) is exactly the
slot amdgpu's KFD compute queues use on this board (ring ids 4/5/6/7/20/21/22/23,
fact M40). A warm boot after Linux finds the MEC still holding that queue's
fetch state, so our "correct" load describes a queue the MEC is already walking
elsewhere — `ACTIVE=1`, `RPTR=0`, never fetches. Dequeuing first, under the same
selection as the load, clears the engine's copy so `amd_hqd_load` programs a
queue the MEC will actually schedule. Gated behind the `\LLMDEQUEUE` ESP flag so
a cycle can enable/disable it without a rebuild (cold boots have no stale state
to clear).

**Citations:**
- amdgpu-wddm facts M44 (defect: fetch state survives the halt, UTCL2 fault at
  the first ring's address) and M58 (fix: dequeue request before the halt;
  second and third bring-ups pass all stages) —
  https://github.com/D-Ogi/amdgpu-wddm/blob/main/docs/facts/data/hardware.yaml
- amdgpu-wddm source, `bc250_kiq_dequeue()`:
  https://github.com/D-Ogi/amdgpu-wddm/blob/main/driver/shim/bc250_gfx.c
- Upstream handshake precedents: `kgd_hqd_destroy()`
  (https://github.com/D-Ogi/amdgpu-wddm/blob/main/driver/amdgpu-import/reference/amdgpu_amdkfd_gfx_v10.c)
  and `gfx_v10_0_kiq_init_register()`'s active branch
  (https://github.com/D-Ogi/amdgpu-wddm/blob/main/driver/amdgpu-import/reference/gfx_v10_0.c)
- Local register cross-check: `kernel_refs/gc_10_1_0_offset.h` (`mmCP_HQD_DEQUEUE_REQUEST
  0x1fc1`) and our `drivers/amd_gfx1013/amd_regs.inc` (`CP_HQD_ACTIVE` local `0x1fab`).

## What this does NOT change

- It does not program a doorbell or the CP wptr poller — those are separate
  steps (`\LLMDOORBELL` / `\LLMPOLLER`).
- It does not zero pointer registers — `amd_hqd_load` overwrites the block.
- It is opt-in: absent `\LLMDEQUEUE`, the bring-up is bit-identical to before.
