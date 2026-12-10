# AQL kernel-dispatch packet audit — item 6 (bc250-gfx1013)

**Subject:** the 64-byte HSA AQL kernel-dispatch packet our BC-250 bare-metal
driver emits, audited against the authoritative HSA spec and fixed where wrong.
Host-only work; nothing was deployed or booted.

## What we emit

`amd_kernel_dispatch` (`drivers/amd_gfx1013/amd_aql.asm`) places a packet at the
ring write pointer and advances it by 16 dwords (one 64-byte packet). The packet
fields are written by `amd_aql_dispatch`
(`drivers/amd_gfx1013/amd_hal.asm`). Offsets match struct `v10_compute_mqd` /
the HSA packet layout exactly: header 0, setup 2, wg_x 4, wg_y 6, wg_z 8,
reserved0 10, grid_x 12, grid_y 16, grid_z 20, private 24, group 28,
kernel_object 32, kernarg 40, reserved2 48, completion_signal 56.

## Spec basis (ground truth, not guesswork)

1. **HSA Platform System Architecture Specification, Version 1.2** (2 May 2018),
   §2.9.1 Table 2–4 "AQL packet header format" and §2.9.6 Table 2–7 "AQL kernel
   dispatch packet format", plus the Limits appendix:
   https://hsafoundation.com/wp-content/uploads/2021/02/HSA-SysArch-1.2.pdf
2. **HSAFoundation/HSA-Runtime-AMD, `include/hsa.h`** — `hsa_packet_header_t`
   (TYPE offset 0 width 8, BARRIER offset 8 width 1,
   ACQUIRE_FENCE_SCOPE offset 9 width 2, RELEASE_FENCE_SCOPE offset 11 width 2),
   `hsa_kernel_dispatch_packet_setup_t` (DIMENSIONS offset 0 width 2; valid
   values 1, 2, or 3) and `hsa_kernel_dispatch_packet_t` (field comments:
   work-group sizes "in work-items", grid sizes "in work-items", reserved0 /
   reserved2 "Must be 0", completion signal handle 0 = no signal):
   https://github.com/HSAFoundation/HSA-Runtime-AMD/blob/master/include/hsa.h
3. **ROCm hrx-system, byte-offset cross-reference** of the dispatch packet
   (setup bits 1:0 = dimension count; workgroup/grid sizes in workitems):
   https://github.com/ROCm/hrx-system/blob/main/docs/reference/amd/gpu/aql/dispatch.md

## Field-by-field comparison (our 1-D dispatch: grid_x = 256 TOTAL work-items,
workgroup_x = 64, i.e. 4 workgroups of 64; the packet records 256, not 4)

| Field | Offset | Size | Spec-required value (our dispatch) | What we wrote before fix | Verdict |
|---|---|---|---|---|---|
| header | 0 | u16 | packet_type = 2 (KERNEL_DISPATCH, bits[7:0]); barrier = 1 (bit 8); acquire/release fence scopes 0; reserved 0 → `0x0102` | `0x0102` (type 2 \| barrier<<8) | **PASS** |
| setup | 2 | u16 | number of dimensions = 1 (bits[1:0]); bits[2:15] reserved 0 → `1` | `3` — kernarg|completion "enables" that **do not exist** in the AQL packet (claimed 3 dimensions) | **FIXED** → `1` |
| workgroup_size_x | 4 | u16 | size in work-items = 64 (NOT size-1) | 64 | **PASS** |
| workgroup_size_y | 6 | u16 | 1 (unused dimension = 1) | 1 | **PASS** |
| workgroup_size_z | 8 | u16 | 1 | 1 | **PASS** |
| reserved0 | 10 | u16 | must be 0 | **not written** — relied on zeroed ring memory | **FIXED** → explicit `0` |
| grid_size_x | 12 | u32 | TOTAL work-items = 256 (NOT workgroup count) | 256 | **PASS** |
| grid_size_y | 16 | u32 | 1 | 1 | **PASS** |
| grid_size_z | 20 | u32 | 1 | 1 | **PASS** |
| private_segment_size | 24 | u32 | 0 bytes per work-item | 0 | **PASS** |
| group_segment_size | 28 | u32 | 0 bytes per work-group | 0 | **PASS** |
| kernel_object | 32 | u64 | kernel descriptor VA | VA passed in rsi | **PASS** |
| kernarg_address | 40 | u64 | kernel argument buffer VA | VA passed in rdx | **PASS** |
| reserved2 | 48 | u64 | must be 0 | 0 | **PASS** |
| completion_signal | 56 | u64 | signal VA (handle 0 = none) | VA passed in r11 | **PASS** |

## Spec points that commonly go wrong here (verified, not assumed)

- **`setup` is the dimension count**, bits [1:0], valid values 1, 2, or 3; the
  remaining bits are reserved. There are no "kernarg present" / "completion
  present" enable bits in an HSA AQL packet — kernarg_address and
  completion_signal are just pointer fields (signal handle 0 = none). Our
  driver previously wrote `3`, i.e. claimed a 3-D dispatch. Corrected to `1`
  for our 1-D dispatch. Source: HSA SysArch 1.2 §2.9.6 Table 2–7 (bits 17:16
  "dimensions"), hsa.h `hsa_kernel_dispatch_packet_setup_t` / width 2.
- **Workgroup sizes hold the size, not size-1.** "measured in work-items",
  "Must be greater than 0". Source: HSA SysArch 1.2 Table 2–7; hsa.h field
  comments on `workgroup_size_x/y/z`.
- **Grid size is TOTAL work-items**, not workgroups. "x dimension of grid
  (measured in work-items)". Grid size = product of the three grid dimensions
  (Limits appendix). Our dispatch: 256 total work-items = 4 workgroups of 64;
  the packet holds 256. Number of workgroups is derived by the CP
  (grid / workgroup), never transmitted.
- **Field offsets** match the spec table byte-for-byte (header 0 … completion
  signal 56). Source: HSA SysArch 1.2 Table 2–7 bit ranges / 8; hsa.h struct
  layout.

## Changes

1. `00-engine/baremetal/drivers/amd_gfx1013/amd_hal.asm` (`amd_aql_dispatch`):
   - `setup` now written as `1` (one dimension) instead of the bogus
     `AMD_AQL_SETUP_KERNARG | AMD_AQL_SETUP_COMPLETION` (3). Those two defines
     described non-existent enable bits and are removed.
   - `reserved0` at offset 10 now explicitly written as `0` (new define
     `AMD_AQL_RESERVED0`) instead of relying on zero-initialized ring memory.
   - `AMD_AQL_SETUP` comment corrected to the spec meaning.
2. `00-engine/baremetal/tests/amd_driver_smoke.asm` (`test_dispatch`): extended
   to assert **every** field at its offset for a known dispatch (grid_x = 256
   total work-items, workgroup_x = 64), including setup, reserved0, grid_y/z,
   private/group sizes, both halves of all three u64 fields, and a canary byte
   past offset 64 proving nothing is written beyond the packet.
3. `bc250/reference/aql-packet.md`: this document.

`amd_aql.asm` (`amd_kernel_dispatch`) needed no change: it passes grid_x as
total work-items and workgroup_x as the size — both already correct per spec —
and `amd_aql_dispatch` fills wg_y/wg_z/grid_y/grid_z = 1 for 1-D.

## Verification (host only, all exit 0)

```
nasm -w-reloc-rel-dword -f elf64 -I. -o /tmp/f.o tests/amd_driver_smoke.asm
ld -static -nostdlib -o /tmp/f /tmp/f.o && /tmp/f          # PASS
python3 tests/reg_offsets.py                                # 0 mismatches
python3 tests/flag_names.py                                 # ok
make amd-efi TARGET=amd-gfx1013                             # PASS
make amd-tests TARGET=amd-gfx1013 (builds + runs the PSP sim) # PASS
```

No board access, no reboot, no GPU writes.


## Does this explain the M2 failure? No.

Recorded deliberately, so nobody later mistakes these fixes for the cause of
`CP_HQD_PQ_RPTR` staying at 0:

- `setup` was 3 (dimensions = 3) where a 1-D dispatch wants 1. With `grid_y` =
  `grid_z` = 1, a 3-D packet still describes the same dispatch, so this is a
  correctness fix, not a behavioural one.
- `reserved0` was left unwritten and relied on a zeroed ring. It *was* zero in
  practice, so again correctness rather than behaviour.

Neither can prevent the MEC from fetching, because fetching never happened - the
packet was never read. They would have mattered on the *next* step (a queue that
fetches but completes nothing), which is exactly the failure mode we would otherwise
have had to debug later with far less information.

So the MEC-retains-fetch-state theory (`\LLMDEQUEUE`, `\LLMSLOT`) plus
`\LLMQOS` remain the only explanation consistent with every measurement.
