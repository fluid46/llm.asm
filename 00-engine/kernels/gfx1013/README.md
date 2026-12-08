# `00-engine/kernels/gfx1013/` — AMD Cyan Skillfish (gfx1013) Kernel Pack

Native AMDGPU machine-code kernels for the LLM.ASM bare-metal BC-250 engine.
**No ROCm, no HIP, no Vulkan at runtime.** These are hand-written AMDGPU ISA
programs, assembled by LLVM's AMDGPU assembler (the AMDGPU analogue of the
NASM/SASS toolchain used for `sm86/`) into an amdhsa code object, then packed
into one flat load image the bare-metal HAL can copy into GPU memory.

## Build

```sh
cd 00-engine/kernels/gfx1013
make            # llvm-mc -> ld.lld -> pack.py ; writes build/
make verify     # disassemble + assert structure (s_endpgm, entry offset, ...)
```

Outputs (in `build/`):

| file | purpose |
|---|---|
| `kernels_gfx1013.img` | self-describing 'GFXK' header (magic/version/count/total + per-kernel name/desc/code/size) followed by the flat load image at a 4 KiB boundary |
| `kernels_gfx1013.inc` | NASM constants: per-kernel descriptor/code offsets + sizes |
| `kernels_gfx1013.json` | machine-readable manifest (tooling/tests) |

## How the bare-metal HAL uses it

1. Allocate GPU-visible memory (GTT on the BC-250) and copy `kernels_gfx1013.img`
   there at a 4 KiB-aligned GPU VA `img_va`.
2. Build an HSA AQL kernel-dispatch packet with
   `kernel_object = img_va + <K>_DESC_OFF` (the `<kernel>.kd` descriptor) and
   `kernarg_address` pointing at the kernel's kernarg buffer.
3. Submit to the MEC arithmetic queue and wait on the completion signal.

The descriptor's `kernel_code_entry_byte_offset` points at the code
(`img_va + <K>_CODE_OFF`), which is why the image preserves ELF vaddrs.

## ABI

- amdhsa, wave64.
- `s[0:1]` = kernarg segment pointer, `s2` = workgroup_id_x, `v0` = workitem_id_x.
- Global access: `global_load/store_dword vdst, v_off32, s[base:base+1]`.
- gfx1013 (gfx10) uses **implicit-vcc** VOPC/VOP2 forms: no `vcc` destination on
  `v_cmp_*` / `v_cndmask_b32_e32`, and VOPC src1 must be a VGPR or inline
  constant (SGPR loop bounds are copied to a VGPR first).
- Loops are uniform (scalar trip count + `s_cbranch_scc0`) with clamped,
  masked tail reads so divergent strided scans stay correct.

## Kernels

| kernel | kernarg | status |
|---|---|---|
| `k_swiglu` | `gate_va u64, up_va u64, out_va u64, n u32` | **assembled** |
| `k_argmax_p1` | `x_va u64, out_val_va u64, out_idx_va u64, n u32` | **assembled** |
| `k_argmax_p2` | `val_va u64, idx_va u64, out_idx_va u64, count u32` | **assembled** |
| `k_rmsnorm` | `x_va, w_va, out_va, dim u32, eps f32` | TODO (needs LDS reduction) |
| `k_gemv_q8_0` | `w_q8_va, x_va, out_va, M u32, K u32` | TODO (V_DOT4 `dp4`-class int8 dot) |
| `k_embed_q8_0` | `w_q8_va, out_va, state_va, dim u32` | TODO |
| `k_rope` | `q_va, k_va, cos_va, sin_va, ...` | TODO |
| `k_attn` | `q_va, kcache_va, vcache_va, out_va, ...` | TODO |
| `k_gemv_q4_k` | `w_q4k_va, x_va, out_va, M u32, K u32` | TODO |

"assembled" = builds into the pack and passes `make verify` (structural). ISA
numerical parity on silicon is **not yet verified** — it requires the bare-metal
AQL dispatch path (`drivers/amd_gfx1013/`, see `bc250/TODO.md`) or an explicitly
Linux-assisted ROCm validation run.
