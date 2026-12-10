# CP — command processor: ucode ports, enable, context

Two register files share this block: the *GFX* CP (`ME`/`PFP`/`CE` — the graphics
ring, `CP_RB0_*`) and the *compute* CP (`MEC`, ME 1/2 — the HQD queue file we
use, `hqd-aql.md`). Everything below is GC segment 0 unless marked otherwise.

| register | local | **abs** | cold (V) | live (V) | we write | meaning |
|---|---|---|---|---|---|---|
| `CP_STAT` | `0x0f40` | `0x021a0` | `0x0` | `0x0` | read-only | nonzero = some CP sub-block is busy. `cp_gfx_enable` polls it to 0 |
| `CP_ME_CNTL` | `0x0f56` | `0x021b6` | `0x15000000` | `0x0` | halt bits cleared | `ME_HALT[28]`, `PFP_HALT[26]`, `CE_HALT[24]` |
| `CP_MEC_CNTL` | `0x0e2d` | `0x0208d` | `0x50000000` | `0x0` | `0` (full write) | `MEC_ME1_HALT[30]`, `MEC_ME2_HALT[28]`, plus 8 pipe-reset bits |
| `CP_MAX_CONTEXT` | `0x1e4e` | `0x030ae` | `0x7` | `0x7` | `0x7` | number of VM contexts − 1. **The firmware already set it** |
| `CP_DEVICE_ID` | `0x1deb` | `0x0304b` | `0x0` | `0x1` | `0x1` | set by `gfx_v10_0_cp_set_max_context`-time init |
| `CP_PFP_UCODE_ADDR` / `_DATA` | `0x5814`/`0x5815` | seg1 `0x0f814`/`0x0f815` | `0xffffffff` | `0xffffffff` | JT only | write-only ucode port |
| `CP_CE_UCODE_ADDR` / `_DATA` | `0x5818`/`0x5819` | seg1 `0x0f818`/`0x0f819` | – | – | JT only | " |
| `CP_HYP_ME_UCODE_ADDR` / `_DATA` | `0x5816`/`0x5817` | seg1 `0x0f816`/`0x0f817` | – | – | not loaded | **no `mmCP_ME_UCODE_ADDR` exists in `gc_10_1_0_offset.h`** — the kernel defines the HYP alias locally (`gfx_v10_0.c:148`), and the bare-metal driver deliberately does not load ME |
| `CP_MEC_ME1_UCODE_ADDR`/`_DATA` | `0x581a`/`0x581b` | seg1 `0x0f81a`/`0x0f81b` | – | – | JT only | " |
| `CP_MEC_ME2_UCODE_ADDR`/`_DATA` | `0x581c`/`0x581d` | seg1 `0x0f81c`/`0x0f81d` | – | – | not loaded | MEC2 only differs from MEC1 if you give it different ucode |
| `CP_CPC_IC_OP_CNTL` | `0x584f` | seg1 `0x0f84f` | – | – | invalidate | MEC instruction-cache invalidate (+ `_COMPLETE` bit) |
| `CP_PFP/ME/CE_IC_OP_CNTL` | `0x5843`/`0x5847`/`0x584b` | seg1 | – | – | invalidate | per-engine IC invalidate |
| `CP_*_IC_BASE_LO/HI`, `CP_*_IC_BASE_CNTL` | `0x5840..` | seg1 | – | – | fw address | where the engine's instruction cache fetches from |

`CP_MAX_CONTEXT`/`CP_DEVICE_ID` at `0x030ae`/`0x0304b` are the two "context"
registers the driver sets from `amd_cp_set_max_context`; both cold values already
equal the working values, so on this part they are *confirmation*, not a step.

## Halt bits: cold is halted, and that is normal (V)

```
cold  CP_ME_CNTL  = 0x15000000   ME_HALT | PFP_HALT | CE_HALT
cold  CP_MEC_CNTL = 0x50000000   MEC_ME1_HALT | MEC_ME2_HALT
works CP_ME_CNTL  = 0x0          CP_MEC_CNTL = 0x0
```

So the firmware hands us a halted CP with *loaded* microcode, and "bring the CP
up" really means three writes and a poll — not a firmware load. The
`CP_*_UCODE_*` ports read `0xffffffff` even on the working GPU (same class of
register as `RLC_GPM_UCODE_*`): **readback of a ucode port proves nothing.**

`gfx_v10_0_cp_gfx_enable(adev, true)` (`gfx_v10_0.c:6087`):

```
CP_ME_CNTL  RMW: ME_HALT=0, PFP_HALT=0, CE_HALT=0
poll CP_STAT == 0                       (usec_timeout, 1 us steps)
```

`gfx_v10_0_cp_compute_enable(adev, true)` (`gfx_v10_0.c:6617`): the `default:`
branch — which is us, GC 10.1.3 is not in the Sienna Cichlid `case` list — writes
**`CP_MEC_CNTL = 0`** as a whole register (after first halting both MEs when
disabling). A read-modify-write here would be wrong: the pipe-reset bits must be 0.

Note `gfx_v10_0_cp_gfx_enable` uses `WREG32_SOC15_RLC` for `IP_VERSION(10,1,2)`
only — 10.1.3 takes the plain path, i.e. a direct MMIO write is correct for us.

## How gfx10 loads CP microcode (S) — and why `LOAD_IP_FW` makes it a no-op

`gfx_v10_0_cp_gfx_load_pfp_microcode()` (`gfx_v10_0.c:6116`), and the identical
CE/ME/MEC functions:

1. copy the whole ucode blob into a GTT buffer,
2. `CP_PFP_IC_BASE_CNTL`: `VMID=0`, `CACHE_POLICY=0`, `EXE_DISABLE=0`,
   **`ADDRESS_CLAMP=1`**;
3. `CP_PFP_IC_BASE_LO/HI = fw_gpu_addr & 0xFFFFF000` — the engine executes from
   *GPU memory*, at a 4 KiB-aligned address **held in a GTT mapping**,
4. `CP_PFP_IC_OP_CNTL.INVALIDATE_CACHE=1`, poll `INVALIDATE_CACHE_COMPLETE`,
5. `CP_PFP_UCODE_ADDR = 0`, then stream **only the jump table**
   (`jt_size` dwords from `jt_offset`) into `CP_PFP_UCODE_DATA`,
6. `CP_PFP_UCODE_ADDR = fw_version`.

So the "microcode load" is a jump table plus a pointer. The image is fetched by
the CP through the instruction cache, which is why `ADDRESS_CLAMP` and the GTT
mapping matter, and why the whole-blob downloads people remember from gfx8 are
long gone.

`gfx_v10_0_cp_resume()` calls this block only for
`load_type != AMDGPU_FW_LOAD_PSP`. In PSP mode `LOAD_IP_FW` has already placed
the images, so the kernel never runs it — see the open question in
`../bringup-sequence.md` §"stages 6-8".

`mmCP_HYP_PFP_UCODE_ADDR` (`gfx_v10_0.c:140`) is a local alias for the *same
offset* `0x5814` as `CP_PFP_UCODE_ADDR`, so either name is correct. For ME the
alias is the *only* name: `gc_10_1_0_offset.h` has no `mmCP_ME_UCODE_ADDR`, and
`gfx_v10_0.c:148` defines `mmCP_HYP_ME_UCODE_ADDR = 0x5816` itself. That is why
`amd_bringup.asm` loads PFP/CE/MEC but not ME — the ME ring is the graphics ring,
which this port does not use.

## What a healthy CP looks like after enable (V)

```
CP_ME_CNTL = 0x00000000   CP_MEC_CNTL = 0x00000000
CP_STAT    = 0x00000000   GRBM_STATUS = 0x00003028 (no CP_BUSY[29], no GUI_ACTIVE[31])
```

`GRBM_STATUS` is identical cold and live, so it only confirms "nothing is busy" —
it does **not** prove the CP is fetching. The only proof of that is a queue's
read pointer advancing (`hqd-aql.md`).
