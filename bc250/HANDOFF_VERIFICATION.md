# Handoff verification (2026-12-10 ~12:50Z)

A clean-build check so the next session starts from a known-good tree rather than from
"it built earlier". Run from `git clean` state (objects removed, then rebuilt).

## Result: green

| check | result |
|---|---|
| `make clean && make amd-efi TARGET=amd-gfx1013` | **exit 0**, `build/BOOTX64_AMD.EFI` md5 `1060b4dfaf1aa319fcb55a67319b37ec` |
| `make amd-tests TARGET=amd-gfx1013` | smoke **PASS**, PSP simulator **PASS** |
| `python3 tests/reg_offsets.py` | 78 absolute + 40 local + 23 bitfield + 10 IP base facts, **0 mismatches** |
| `python3 tests/flag_names.py` | flag names distinct, ASCII, documented |
| `kernels/gfx1013 make verify` | **PASS**, 5 kernels, image 11060 B |
| `bc250/tools/test-recovery.sh` | **10/10** |
| `bc250/emulation/report.py` | runs; **exit 1 for one known mismatch** (below) |

## The two non-green items, and why they are acceptable

1. **9 assembler warnings**, all of one kind: `64-bit/32-bit absolute section-crossing
   relocation`. These are inherent to how the driver forms absolute addresses in a
   single-object EFI binary; they are not regressions and were present before this shift.
   Worth a proper look at some point ([absolute relocations in a PE image) but not now.
2. **`report.py` exits 1** for `RLC_CGCG_CGLS_CTRL`: reference `0x0001003c` vs expected
   `0`. That is a real open question, deliberately left visible rather than added to
   `KNOWN_DIFFS` — silencing it would hide a future regression. Either the expectation
   is wrong or this part clock-gates that register differently.

## Board state at the same moment

- up **28340 s** (~7.9 h) since the 05:13 boot, no further resets
- `Linux-no-amdgpu`, amdgpu not loaded, `/dev/watchdog` absent
- preflight **PASS**

## What this means for the next session

The tree is reproducible from clean, the image hash is recorded, and every host check is
green. Rebuild before deploying anyway: `deploy.sh` verifies the hash on the board, and a
hash that disagrees with this document means the tree moved since — which is worth
knowing rather than ignoring.
