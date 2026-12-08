# PSP/BC-250 Simulation Harness Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development or superpowers:executing-plans. Steps use checkbox (`- [ ]`) syntax.

**Goal:** Give the BC-250 bring-up a behavioural MMIO + PSP-command harness that runs the real driver asm on the host with verbose output, plus a captured ground-truth PSP command stream from the working Linux kernel.

**Architecture:** A NASM host test (`tests/amd_psp_sim.asm`) interposes `amd_rreg32`/`amd_wreg32`, owns a synthetic register file, models the PSP mailbox/GPCOM ring as a command state machine (`SETUP_TMR`, `LOAD_IP_FW`, `LOAD_TOC`, `AUTOLOAD_RLC`) and models the RLC (`RLC_CNTL`, `RLC_GPM_STAT[22]`, write-only GPM port). It runs `amd_gpu_bringup` in PSP mode and asserts the sequence. A separate tiny kprobe module on the board (`tools/psp_capture/`) captures the working kernel's real command stream to calibrate and replay it.

**Tech Stack:** NASM (`-f elf64`), `ld -static -nostdlib`, Linux syscalls for output; GNU C + kernel headers for the kprobe module.

**Spec:** `bc250/PSP_PLAN.md` + the kernel reference (`amdgpu_psp.c`, `psp_v11_0_8.c`, `psp_gfx_if.h`, `amdgpu_ucode.h`) and this session's findings.

## Global Constraints

- Real driver asm is the unit under test; the harness never reimplements driver logic.
- PSP command layouts are taken verbatim from `psp_gfx_if.h`: `struct psp_gfx_cmd_resp` resp at +864, cmd union at +28; `cmd_setup_tmr` = `{lo,hi,size,bitfield(virt_phy_addr=1),sys_lo,sys_hi}`; `cmd_load_ip_fw` = `{lo,hi,size,fw_type}`.
- Board reference behaviour: `psp->autoload_supported=false` (IP 11.0.8 + `AMD_APU_IS_CYAN_SKILLFISH2`); no SOS/TOC; path is `SETUP_TMR(4 MiB, 1 MiB aligned) -> LOAD_IP_FW -> rlc_start`.
- Success signal: `RLC_GPM_STAT[22]==0` with `RLC_CNTL[0]==1`.
- Host tests must exit 0; never wedge (no unbounded host spins).
- Keep the existing `amd_driver_smoke.asm` green.

## Review Focus

- `SETUP_TMR` payload drift (missing `virt_phy_addr`/`system_phy_addr`) — the bug that wedged hardware.
- Ring frame addressing/wrap and fence-index monotonicity.
- `LOAD_IP_FW` fw_type/address/size for RLC_G.
- The PSP path must not touch `RLC_GPM_UCODE_ADDR/DATA` (write-only, stalls).
- The model must fail loudly on a command sequence that diverges from the kernel's.

---

### Task 1: PSP command-buffer byte assertions

**Files:**
- Modify: `00-engine/baremetal/tests/amd_driver_smoke.asm` (`test_psp`)
- Test: same file

**Interfaces:**
- Consumes: `amd_psp_setup_tmr(rdi=ring, esi=size, rdx=cmd, rcx=fence, r8=addr, r9d=size)`, `amd_psp_load_ip_fw(..., r8=addr, r9d=size, r10d=type)`.
- Produces: nothing new.

- [ ] **Step 1: Write the failing assertions.** After calling `amd_psp_setup_tmr`, assert `[amd_psp_cmd_buf+8]==5`, `+28==addr_lo`, `+32==addr_hi`, `+36==size`, `+40==2`, `+44==addr_lo`, `+48==addr_hi`. After `amd_psp_load_ip_fw`, assert `+8==6`, `+40==fw_type`.
- [ ] **Step 2: Run.** `nasm -Wall -f elf64 -I. -o /tmp/s.o tests/amd_driver_smoke.asm && ld -static -nostdlib -o /tmp/s /tmp/s.o && /tmp/s; echo $?` — expect FAIL before the fix (already fixed, so expect PASS; revert-check by inspecting the pre-fix code path in a comment).
- [ ] **Step 3: Fix** any payload mismatch.
- [ ] **Step 4: Re-run** — expect exit 0.
- [ ] **Step 5: Commit.**

### Task 2: PSP engine + RLC model harness

**Files:**
- Create: `00-engine/baremetal/tests/amd_psp_sim.asm`

**Interfaces:**
- Consumes: all driver `api` symbols as in `amd_driver_smoke.asm`; `BC_*` context offsets; `mk_fw` synthetic header shape.
- Produces: `_start` harness; `psp_engine`; `sim_*` state words; exit code = number of failures.

Steps:
- [ ] Rename `amd_mmio.asm`'s accessors to `*_raw`, then interpose.
- [ ] Synthetic register file + boot-services stubs (`amd_alloc_low*`, markers) that place buffers in the file.
- [ ] `psp_engine`: ring-init response, frame walk, cmd dispatch, fence write.
- [ ] RLC model: clear `RLC_GPM_STAT[22]` only after LOAD_IP_FW(RLC_G) + `RLC_CNTL[0]=1`; model the GPM port as non-draining.
- [ ] Run `amd_gpu_bringup` with `BC_FLAGS=1|4`; assert stage 0, `RLC_CNTL[0]=1`, `RLC_GPM_STAT[22]=0`, no GPM-port writes.
- [ ] Verbose trace behind a runtime flag.
- [ ] Commit.

### Task 3: Live PSP command-stream capture

**Files:**
- Create: `tools/psp_capture/pspc.c`, `tools/psp_capture/Makefile`, `tools/psp_capture/README.md`

- [ ] kprobe module hooking `psp_cmd_submit_buf` (args in `regs->dx`), dumping `cmd_id` + payload to a debugfs/trace sink.
- [ ] Load + trigger (rebind or early-load), capture, save to `bc250/reference/psp-trace-YYYY-MM-DD.txt`.
- [ ] Calibrate the Task 2 model from the trace; replay.

---

## Status (2026-12-08)

- **Task 1 — done.** `tests/amd_driver_smoke.asm` byte-checks the `SETUP_TMR`
  and `LOAD_IP_FW` payloads; verified to fail when the
  `virt_phy_addr`/`system_phy_addr` fields are removed.
- **Task 2 — done.** `tests/amd_psp_sim.asm` runs the real `amd_gpu_bringup` in
  PSP mode against a synthetic PSP/RLC model, prints the trace, and asserts
  stage 0 + `RLC_GPM_STAT[22]==0` + `RLC_CNTL[0]==1` + no `AUTOLOAD_RLC` + no
  GPM-port writes. `make -C 00-engine/baremetal amd-tests` runs it.
- **Task 3 — module done, capture pending a safe trigger.** `tools/psp_capture/`
  builds and arms on the board. The boot-time capture needs the module in the
  initramfs ahead of amdgpu; a driver rebind is unsafe (hangs the host). The
  live firmware-state oracle (debugfs) is recorded in
  `bc250/reference/amdgpu-firmware-info-2026-12-08.txt`.
