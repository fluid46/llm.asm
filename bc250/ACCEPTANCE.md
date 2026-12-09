# ACCEPTANCE — BC-250 end-to-end gates

The product is "llm.asm, ported to the BC-250, running as the original project
does". All of these were achieved upstream; nothing new is being invented. Only
the VRAM number is hardware-adjusted (16 GB shared on the BC-250).

## Initial gates (must reach first)

| # | Gate | Upstream baseline | BC-250 status |
|---|---|---|---|
| G1 | **Boots via UEFI, zero OS / Ring 0** | `BOOTX64.EFI`, ExitBootServices, private GDT/IDT/CR3 | 🟡 AMD `BOOTX64_AMD.EFI` builds (PE32+); boots to probe/TUI with payload staging stubbed. Not yet run on hardware. |
| G2 | **Full model inference on the GPU** | Qwen3.5-35B-A3B Q4_K_M, 194–226 tok/s | ❌ blocked on the rest of GPU init (`TODO` P0) + real payload staging |
| G3 | Live 1280x800 GOP framebuffer with TUI | shared UI code | ❌ not yet exercised on AMD |
| G4 | Model memory within budget | 22398/24576 MiB VRAM | 🟡 target ~13–14 GiB of the shared 16 GB. **Note:** with amdgpu defaults the GPU can address only ~512 MiB (the `gart_size` default); the 13–14 GiB target assumes a raised `gart_size` under Linux, and in bare metal a GPUVM window we size ourselves. See `ARCHITECTURE.md` §5. |

## Final gates (after initial)

| # | Gate | Upstream baseline | BC-250 status |
|---|---|---|---|
| G5 | `set_theme(preset=cyberpunk)` | shared theme code | ⬜ later | (comment from administrator) can be parked, i think the 'cyberpunk theme' is ugly, eventually i will instruct the model through the TUI to make its own theme WHILST ITS RUNNING! |
| G6 | nvtop-style GPU HUD | live temp/pstate/VRAM | 🟡 telemetry primitives exist; HUD wiring pending |
| G7 | HTTP inference on `:8080` via e1000 | `e1000` + HTTP/SSE | ⬜ later |

## What this means for the port

G1–G4 are one dependency chain: **GPU init → kernels → GGUF weights → KV cache →
decode loop**. Until `TODO` P0 completes (CP/RLC/MEC init + AQL queue), G2 cannot
be met and G1 cannot show inference. G3 needs only an AMD image build (P1-1).
G5–G7 reuse existing model-agnostic code once G1/G2 work.

## Reviewer note

An independent evidence-based reviewer steers only verified Critical/High issues.
Non-blocking findings are recorded here and in `PROJECT_STATUS.md` for checkpoint
review:

- **NB1** KFD reports 24 CU on the test board while the SPI dispatch gate is open
  (`RESEARCH.md` §0). Must be measured before claiming 40 CU.
- **NB2** The ME microcode register pair is absent from the gfx10.1 headers
  (upstream uses SR-IOV `CP_HYP_ME_UCODE_*` aliases). Confirm on hardware.
- **NB3** `tui_hud.inc` telemetry still routes through NVIDIA RM shims.
- **NB4** The kernel pack's ISA has not executed on silicon; only structural
  verification so far.
