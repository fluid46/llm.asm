# gfx1013 kernel review (workqueue item 10)

Scope: the five kernels in `00-engine/kernels/gfx1013/kernels_gfx1013.s`
(`k_swiglu`, `k_argmax_p1`, `k_argmax_p2`, `k_gemv_q8_0`, `k_smoke`), reviewed against
the gfx1013 encoding traps this project already hit. `make verify` passes all five
(11060 B image, every kernel `endpgm=True`).

## Trap-by-trap

| trap | finding |
|---|---|
| VOPC takes an **implicit** `vcc_lo`; no `vcc` operand | **clean.** All compares are `v_cmp_*` + `v_cndmask_b32_e32` with no explicit vcc; the file header documents the rule. Between compare and cndmask only `v_min_u32`/`v_lshrrev`/`v_and`/`v_mul`/`v_add` appear, none of which clobber vcc |
| **no SGPR src1 in VOPC** | **clean.** Every VOPC has both operands in VGPRs (`v_cmp_lt_u32 v1, v7`, `v_cmp_ge_u32 v1, v7`) |
| VOP2 with SGPR src1 is fine | `v_add_f32 v5, v5, s15` in `k_swiglu` - legal in VOP2 |
| `v_dot4` for int8 (no matrix cores) | **not used.** `k_gemv_q8_0` does int8 via `v_cvt_f32_i32` then scaled `v_mul_f32`, so it is a scalar-dot formulation rather than a dot-product instruction - correct for gfx1013, slower than necessary |
| `global_load` address = `s[lo:hi] + VGPR` | consistent: `global_load_ushort v7, v5, s[14:15]`, `global_load_sbyte v8, v6, s[14:15]`, `global_load_dword v10, v9, s[6:7]` |

## The one thing checked by hand, because it is where a silent wrong answer lives

`k_gemv_q8_0`'s q8_0 indexing:

```
block  = idx >> 5            v_lshrrev_b32 v3, 5, v11
within = idx & 31            v_and_b32 v4, 31, v11
base   = block * 34          v_mul_lo_u32 v5, v3, 34
scale  at base               global_load_ushort v7, v5
q[idx] at base + 2 + within  v_add_nc_u32 v6, v5, 2 ; v_add_nc_u32 v6, v6, v4
```

A q8_0 block is a 2-byte fp16 scale followed by 32 int8 values = **34 bytes**, so scale
at `base` and element at `base + 2 + within` is right. The tail is made safe by
`v_min_u32 v11, v1, v11` (clamp to `K-1`) before any address is formed, and the
out-of-range lanes are masked afterwards rather than relying on a speculative load.

Conclusion: no encoding defect found. The review's value is the checklist - these are
the traps that produce plausible-looking garbage rather than a crash, and they are the
ones worth re-checking if a kernel ever returns wrong numbers on silicon.
