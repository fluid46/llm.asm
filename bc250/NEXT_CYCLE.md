# Next cycle: one page, in order

Written 2026-12-10 ~12:40Z after the unattended shift. Read this and nothing else to run
the next supervised session. Details live in `plans/2026-12-10-m2-scheduling-plan.md`.

## State at handoff

- Board up on `Linux-no-amdgpu`, amdgpu **not** loaded, `/dev/watchdog` **absent**,
  preflight PASS, stable 7.5 h since the incident.
- Six flags implemented and host-tested; **none** has ever run on hardware.
- Nothing deployed.

## Before anything risky: arm the watchdog properly

The EFI-armed TCO cannot survive POST, and a hand-started keepalive does not survive a
reboot (`incidents/2026-12-10-unexplained-reboot.md`). So:

1. Boot normal Linux (amdgpu loaded is fine — it is not needed for a GPU cycle but the
   watchdog needs a running kernel).
2. `modprobe sp5100_tco; /root/bc250-tools/wd.sh &` — then **verify**
   `cat /sys/class/watchdog/watchdog0/state` says `active`.
3. Only then touch the GPU.

If `state` is not `active`, stop. Do not run a cycle on the assumption that it is.

## Order of work

1. **Deploy** `build/BOOTX64_AMD.EFI` (rebuild first; the tree moved a long way today) via
   `/root/bc250-tools/bc250-deploy.sh`, which refuses without a preflight PASS.
2. **ESP flags for cycle 1:** `\LLMM2 \LLMPSP \LLMCPUCODE \LLMDEQUEUE \LLMSLOT`.
   Not `\LLMQOS`, not `\LLMDOORBELL`, not `\LLMPOLLER`.

   **`\LLMPROBE` is on the ESP right now and MUST be removed.** It makes the image
   snapshot and exit before the bring-up, so cycle 1 would produce a probe dump and
   nothing else - a wasted power cycle. Also still present from earlier runs:
   `\LLMDOORBELL` (remove) and the stale `LLMR*.DAT` files (harmless, but delete them so
   the new cycle's dumps are unambiguous).

   Verified at 13:20Z: ESP has `LLMM2 LLMPSP LLMCPUCODE LLMDOORBELL LLMPROBE` and is
   **missing** `LLMDEQUEUE` and `LLMSLOT`, so the deploy step must add those two.

3. **The image on the ESP is stale.** It is `87049762df713b32fba4f3f22446a2b0` (the
   LLMPROBE build); the verified clean build is
   `1060b4dfaf1aa319fcb55a67319b37ec`. Re-deploy from a fresh build - do not trust the
   ESP copy.
   Rationale: `\LLMDEQUEUE` + `\LLMSLOT` both attack stale state left by the previous
   tenant (Linux's KFD queues), which is the best-supported theory and the cheapest test.
4. **Read after the boot, before deciding:** `\LLMBOOT.DAT`, `\LLMFAIL.DAT`, `\LLMR0.DAT`.

## What to look for (this image finally has the right instruments)

| observation | meaning |
|---|---|
| `0xF0005` (`CP_HQD_ERROR`, captured **before** the block copy) | the CP's own verdict. Never measured before — every earlier "CP_HQD_ERROR=0" was our own value |
| `0xF0004` (rptr word in our memory) | the **only** trustworthy "did it fetch" signal; the CP writes it, we never do |
| `CP_HQD_PQ_RPTR` in the dump | ours if no fetch, so weak evidence; use `0xF0004` instead |
| `0xecaa` (`RLC_CP_SCHEDULERS`) | zero = the RLC was told about no queue (item I; gates `\LLMSCHED`) |
| marker `0x8e7`-`0x8ea` | if it wedges, the last one names the write |

## Decision matrix

| outcome | read | next |
|---|---|---|
| `0xF0004` non-zero, completion signal set | M2 **met** | go to rung 2 (`plans/2026-12-11-rung2-gemv-validation.md`) |
| `0xF0004` non-zero, no completion | queue scheduled, work not finishing | `CP_HQD_ERROR` (`0xF0005`), then the AQL packet (already spec-audited) |
| `0xF0004` still 0, `0xF0005` non-zero | **the CP is reporting a fault** — new information | decode `0xF0005` first; nothing else matters until it is understood |
| `0xF0004` still 0, `0xF0005` 0 | stale-state theory wrong | add `\LLMQOS`; then read `RLC_CP_SCHEDULERS` and decide item 3; if still nothing, item 8's structural question (AQL without `MAP_QUEUES`) is the remaining explanation |
| wedge at a marker | last marker | that write is the culprit; it is the one added this cycle |

## What would falsify the current theory

The theory is "the queue is correctly described but never scheduled, because of stale
state from the previous tenant (MEC fetch state, the reused slot, or a stale WPTR/RPTR
pair)". It is falsified by: `0xF0004` staying 0 while `0xF0005` is also 0 **and** the
dequeue+slot change applied. That result would say the MEC is not simply confused — and
would make item 8's structural question (whether an AQL queue can be scheduled without
`MAP_QUEUES`) the next thing to act on, with a KIQ as the deliverable.

## Do not

- Do not tune more MQD values by inference; every one is now measured against a live
  queue and matches.
- Do not enable more than the two planned flags in cycle 1. Six flags exist; enabling
  them all at once would waste the one cycle that can distinguish them.
